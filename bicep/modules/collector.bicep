// ---------------------------------------------------------------------------
// Everything that lives in the collector resource group: ASG, NIC NSG,
// optional PIPs and internal LB, NICs, VMs, log disks, AMA / Entra SSH
// extensions, DCR + associations, diagnostic settings and the Blob archive.
// Mirrors terraform/{network,compute,monitoring,storage}.tf.
// ---------------------------------------------------------------------------
param location string
param suffix string
param tags object

// Network
param subnetId string
param privateIpAddresses string[]
param syslogAllowedSourceCidrs string[]
param sshCidrs string[]
param enableTls bool
param lbEnabled bool
param lbPrivateIpAddress string
param enablePublicIp bool

// Compute
param vmCount int
param vmSize string
param zones string[]
param sourceImage object
param ubuntuPro bool
param adminUsername string
param adminSshPublicKey string
param osDiskType string
param osDiskSizeGb int
param dataDiskSizeGb int
param dataDiskType string
param encryptionAtHostEnabled bool
param diskEncryptionSetId string
param acceleratedNetworkingEnabled bool
param enableEntraSshLogin bool
param entraAdminGroupObjectIds string[]

// Monitoring
param enableAma bool
param enableDcr bool
param workspaceId string
param workspaceLocation string
param workspaceName string
param dcrSyslogFacilities string[]
param dcrSyslogLogLevels string[]
param dcrCefFacilities string[]
param enableDiagnosticSettings bool

// Archive
param enableBlobArchive bool
param archiveAccountName string
param archiveContainerName string
param archiveReplicationType string
param archiveSoftDeleteDays int
param archiveImmutable bool
param blobRetentionDays int
param privateEndpointSubnetId string
param blobPrivateDnsZoneId string

// ---------------------------------------------------------------------------
// Locals
// ---------------------------------------------------------------------------
var names = {
  nsg: 'nsg-${suffix}-001'
  asg: 'asg-${suffix}-001'
  lb: 'lbi-${suffix}-001'
  avset: 'avail-${suffix}-001'
  dcr: 'dcr-${suffix}-001'
}

// One entry per collector, spread round-robin over the zones.
var instances = [for i in range(0, vmCount): {
  key: padLeft(string(i + 1), 2, '0')
  name: 'vm-${suffix}-${padLeft(string(i + 1), 2, '0')}'
  zone: empty(zones) ? '' : zones[i % length(zones)]
  privateIp: empty(privateIpAddresses) ? '' : privateIpAddresses[i]
}]

var useAvset = empty(zones)
var hasDataDisk = dataDiskSizeGb > 0
var hasDes = !empty(diskEncryptionSetId)
var cefEnabled = !empty(dcrCefFacilities)
var dcrEnabled = enableAma && enableDcr

var syslogPorts = concat([
  { name: 'syslog-udp-514', protocol: 'Udp', port: 514 }
  { name: 'syslog-tcp-514', protocol: 'Tcp', port: 514 }
], enableTls ? [{ name: 'syslog-tls-6514', protocol: 'Tcp', port: 6514 }] : [])

// Built-in role definition IDs.
var roleVmAdminLogin = '1c0163c0-47e6-4577-8991-ea5c82e286e4' // Virtual Machine Administrator Login
var roleBlobDataContributor = 'ba92f5b4-2d11-453d-a403-e96b0029c9fe' // Storage Blob Data Contributor

// ---------------------------------------------------------------------------
// ASG + NIC-level NSG (least privilege on top of the LZ subnet NSG)
// ---------------------------------------------------------------------------
resource asg 'Microsoft.Network/applicationSecurityGroups@2024-05-01' = {
  name: names.asg
  location: location
  tags: tags
}

var syslogRules = [for (p, idx) in syslogPorts: {
  name: 'Allow-${p.name}-Inbound'
  properties: {
    description: 'Syslog from approved Landing Zone source ranges only'
    priority: 200 + idx * 10
    direction: 'Inbound'
    access: 'Allow'
    protocol: p.protocol
    sourcePortRange: '*'
    destinationPortRange: string(p.port)
    sourceAddressPrefixes: syslogAllowedSourceCidrs
    destinationApplicationSecurityGroups: [{ id: asg.id }]
  }
}]

var sshRule = empty(sshCidrs) ? [] : [{
  name: 'Allow-SSH-Bastion-Inbound'
  properties: {
    description: 'SSH from Azure Bastion (and explicit admin ranges) only'
    priority: 300
    direction: 'Inbound'
    access: 'Allow'
    protocol: 'Tcp'
    sourcePortRange: '*'
    destinationPortRange: '22'
    sourceAddressPrefixes: sshCidrs
    destinationApplicationSecurityGroups: [{ id: asg.id }]
  }
}]

var probeRule = !lbEnabled ? [] : [{
  name: 'Allow-AzureLoadBalancer-Probe-Inbound'
  properties: {
    priority: 310
    direction: 'Inbound'
    access: 'Allow'
    protocol: 'Tcp'
    sourcePortRange: '*'
    destinationPortRange: '514'
    sourceAddressPrefix: 'AzureLoadBalancer'
    destinationApplicationSecurityGroups: [{ id: asg.id }]
  }
}]

// Explicit deny overrides the default AllowVnetInBound (65000) rule.
var denyRule = [{
  name: 'Deny-All-Inbound'
  properties: {
    priority: 4000
    direction: 'Inbound'
    access: 'Deny'
    protocol: '*'
    sourcePortRange: '*'
    destinationPortRange: '*'
    sourceAddressPrefix: '*'
    destinationAddressPrefix: '*'
  }
}]

resource nsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: names.nsg
  location: location
  tags: tags
  properties: {
    securityRules: concat(syslogRules, sshRule, probeRule, denyRule)
  }
}

// ---------------------------------------------------------------------------
// Optional public IP - break-glass SSH only, when no Bastion exists.
// ---------------------------------------------------------------------------
resource pip 'Microsoft.Network/publicIPAddresses@2024-05-01' = [for inst in instances: if (enablePublicIp) {
  name: 'pip-${suffix}-${inst.key}'
  location: location
  tags: tags
  sku: { name: 'Standard' }
  zones: empty(inst.zone) ? null : [inst.zone]
  properties: {
    publicIPAllocationMethod: 'Static'
  }
}]

// ---------------------------------------------------------------------------
// Optional zone-redundant internal Standard Load Balancer.
// Client source IPs are preserved, so per-sender log separation still works.
// ---------------------------------------------------------------------------
var lbFeId = resourceId('Microsoft.Network/loadBalancers/frontendIPConfigurations', names.lb, 'fe-syslog')
var lbBeId = resourceId('Microsoft.Network/loadBalancers/backendAddressPools', names.lb, 'be-syslog')
var lbProbeId = resourceId('Microsoft.Network/loadBalancers/probes', names.lb, 'probe-tcp-514')

resource lb 'Microsoft.Network/loadBalancers@2024-05-01' = if (lbEnabled) {
  name: names.lb
  location: location
  tags: tags
  sku: { name: 'Standard', tier: 'Regional' }
  properties: {
    frontendIPConfigurations: [
      {
        name: 'fe-syslog'
        zones: empty(zones) ? null : zones
        properties: {
          subnet: { id: subnetId }
          privateIPAllocationMethod: empty(lbPrivateIpAddress) ? 'Dynamic' : 'Static'
          privateIPAddress: empty(lbPrivateIpAddress) ? null : lbPrivateIpAddress
        }
      }
    ]
    backendAddressPools: [{ name: 'be-syslog' }]
    probes: [
      {
        name: 'probe-tcp-514'
        properties: {
          protocol: 'Tcp'
          port: 514
          intervalInSeconds: 5
          numberOfProbes: 2
          probeThreshold: 1
        }
      }
    ]
    loadBalancingRules: [for p in syslogPorts: {
      name: p.name
      properties: {
        protocol: p.protocol
        frontendPort: p.port
        backendPort: p.port
        frontendIPConfiguration: { id: lbFeId }
        backendAddressPool: { id: lbBeId }
        probe: { id: lbProbeId }
        disableOutboundSnat: true
        idleTimeoutInMinutes: 30
        enableTcpReset: p.protocol == 'Tcp'
        loadDistribution: 'Default'
      }
    }]
  }
}

// ---------------------------------------------------------------------------
// NICs - private only by default; NSG, ASG and LB pool attached inline.
// ---------------------------------------------------------------------------
resource nic 'Microsoft.Network/networkInterfaces@2024-05-01' = [for (inst, i) in instances: {
  name: 'nic-${suffix}-${inst.key}'
  location: location
  tags: tags
  dependsOn: [lb]
  properties: {
    enableAcceleratedNetworking: acceleratedNetworkingEnabled
    networkSecurityGroup: { id: nsg.id }
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          primary: true
          subnet: { id: subnetId }
          privateIPAllocationMethod: empty(inst.privateIp) ? 'Dynamic' : 'Static'
          privateIPAddress: empty(inst.privateIp) ? null : inst.privateIp
          publicIPAddress: enablePublicIp ? { id: pip[i].id } : null
          applicationSecurityGroups: [{ id: asg.id }]
          loadBalancerBackendAddressPools: lbEnabled ? [{ id: lbBeId }] : []
        }
      }
    ]
  }
}]

// ---------------------------------------------------------------------------
// Availability: zones by default; Availability Set when the region has none.
// ---------------------------------------------------------------------------
resource avset 'Microsoft.Compute/availabilitySets@2024-07-01' = if (useAvset) {
  name: names.avset
  location: location
  tags: tags
  sku: { name: 'Aligned' } // managed disks
  properties: {
    platformFaultDomainCount: 2
    platformUpdateDomainCount: 5
  }
}

// ---------------------------------------------------------------------------
// Dedicated log disk -> mounted at /var/log/remote by Ansible (LUN 0).
// ---------------------------------------------------------------------------
resource logDisk 'Microsoft.Compute/disks@2024-03-02' = [for inst in instances: if (hasDataDisk) {
  name: 'disk-${suffix}-${inst.key}-logs'
  location: location
  tags: tags
  zones: empty(inst.zone) ? null : [inst.zone]
  sku: { name: dataDiskType }
  properties: {
    creationData: { createOption: 'Empty' }
    diskSizeGB: dataDiskSizeGb
    encryption: hasDes ? {
      type: 'EncryptionAtRestWithCustomerKey'
      diskEncryptionSetId: diskEncryptionSetId
    } : null
    networkAccessPolicy: 'DenyAll'
    publicNetworkAccess: 'Disabled'
  }
}]

// ---------------------------------------------------------------------------
// Collector VMs - Ubuntu 26.04 LTS Gen2, Trusted Launch, host encryption,
// system-assigned identity, managed boot diagnostics, no password auth.
// cloud-init is shared with the Terraform edition (static on purpose).
// ---------------------------------------------------------------------------
var cloudInit = loadTextContent('../../terraform/templates/cloud-init.yaml')

resource vm 'Microsoft.Compute/virtualMachines@2024-07-01' = [for (inst, i) in instances: {
  name: inst.name
  location: location
  tags: union(tags, { Role: 'syslog-collector' })
  zones: empty(inst.zone) ? null : [inst.zone]
  identity: { type: 'SystemAssigned' }
  properties: {
    availabilitySet: useAvset ? { id: avset.id } : null
    hardwareProfile: { vmSize: vmSize }
    licenseType: ubuntuPro ? 'UBUNTU_PRO' : null
    storageProfile: {
      imageReference: sourceImage
      osDisk: {
        name: 'osdisk-${suffix}-${inst.key}'
        createOption: 'FromImage'
        caching: 'ReadWrite'
        diskSizeGB: osDiskSizeGb
        deleteOption: 'Delete'
        managedDisk: {
          storageAccountType: osDiskType
          diskEncryptionSet: hasDes ? { id: diskEncryptionSetId } : null
        }
      }
      dataDisks: hasDataDisk ? [
        {
          lun: 0
          createOption: 'Attach'
          caching: 'None' // write-heavy workload
          deleteOption: 'Detach'
          managedDisk: { id: logDisk[i].id }
        }
      ] : []
    }
    osProfile: {
      computerName: inst.name
      adminUsername: adminUsername
      customData: base64(cloudInit)
      linuxConfiguration: {
        disablePasswordAuthentication: true
        provisionVMAgent: true
        ssh: {
          publicKeys: [
            {
              path: '/home/${adminUsername}/.ssh/authorized_keys'
              keyData: adminSshPublicKey
            }
          ]
        }
        // OS-level unattended-upgrades installs patches (configured by Ansible);
        // Azure Update Manager still assesses compliance.
        patchSettings: {
          patchMode: 'ImageDefault'
          assessmentMode: 'AutomaticByPlatform'
        }
      }
    }
    // MCSB: Trusted Launch + encryption at host.
    securityProfile: {
      securityType: 'TrustedLaunch'
      uefiSettings: {
        secureBootEnabled: true
        vTpmEnabled: true
      }
      encryptionAtHost: encryptionAtHostEnabled
    }
    networkProfile: {
      networkInterfaces: [{ id: nic[i].id, properties: { primary: true } }]
    }
    diagnosticsProfile: {
      bootDiagnostics: { enabled: true } // managed storage account
    }
  }
}]

// ---------------------------------------------------------------------------
// Extensions. Azure serialises extension operations per VM, so they are
// chained with dependsOn. The Ansible CSE is added later by ansible-cse.bicep.
// ---------------------------------------------------------------------------
resource ama 'Microsoft.Compute/virtualMachines/extensions@2024-07-01' = [for (inst, i) in instances: if (enableAma) {
  parent: vm[i]
  name: 'AzureMonitorLinuxAgent'
  location: location
  tags: tags
  properties: {
    publisher: 'Microsoft.Azure.Monitor'
    type: 'AzureMonitorLinuxAgent'
    typeHandlerVersion: '1.0'
    autoUpgradeMinorVersion: true
    enableAutomaticUpgrade: true
  }
}]

resource entraSsh 'Microsoft.Compute/virtualMachines/extensions@2024-07-01' = [for (inst, i) in instances: if (enableEntraSshLogin) {
  parent: vm[i]
  name: 'AADSSHLoginForLinux'
  location: location
  tags: tags
  dependsOn: [ama[i]]
  properties: {
    publisher: 'Microsoft.Azure.ActiveDirectory'
    type: 'AADSSHLoginForLinux'
    typeHandlerVersion: '1.0'
    autoUpgradeMinorVersion: true
  }
}]

// Every (VM, group) pair, flattened because Bicep has no nested loops.
var groupCount = length(entraAdminGroupObjectIds)
var entraPairs = [for n in range(0, enableEntraSshLogin ? vmCount * groupCount : 0): {
  vm: n / groupCount
  group: entraAdminGroupObjectIds[n % groupCount]
}]

resource entraSshAdmin 'Microsoft.Authorization/roleAssignments@2022-04-01' = [for p in entraPairs: {
  name: guid(vm[p.vm].id, p.group, roleVmAdminLogin)
  scope: vm[p.vm]
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleVmAdminLogin)
    principalId: p.group
    principalType: 'Group'
  }
}]

// ---------------------------------------------------------------------------
// Data Collection Rule: syslog received by rsyslog -> local AMA -> workspace.
// The DCR must live in the workspace's region; it is placed in this RG.
// ---------------------------------------------------------------------------
resource dcr 'Microsoft.Insights/dataCollectionRules@2023-03-11' = if (dcrEnabled) {
  name: names.dcr
  location: workspaceLocation
  kind: 'Linux'
  tags: tags
  properties: {
    description: 'Central syslog collector: forward received syslog to ${workspaceName}'
    dataSources: {
      syslog: concat([
        {
          name: 'syslog-remote'
          streams: ['Microsoft-Syslog']
          facilityNames: dcrSyslogFacilities
          logLevels: dcrSyslogLogLevels
        }
      ], cefEnabled ? [
        {
          name: 'cef-remote'
          streams: ['Microsoft-CommonSecurityLog']
          facilityNames: dcrCefFacilities
          logLevels: ['*']
        }
      ] : [])
    }
    destinations: {
      logAnalytics: [
        {
          name: 'law-central'
          workspaceResourceId: workspaceId
        }
      ]
    }
    dataFlows: concat([
      {
        streams: ['Microsoft-Syslog']
        destinations: ['law-central']
      }
    ], cefEnabled ? [
      {
        streams: ['Microsoft-CommonSecurityLog']
        destinations: ['law-central']
      }
    ] : [])
  }
}

resource dcra 'Microsoft.Insights/dataCollectionRuleAssociations@2023-03-11' = [for (inst, i) in instances: if (dcrEnabled) {
  name: 'dcra-${suffix}-${inst.key}'
  scope: vm[i]
  dependsOn: [ama[i]]
  properties: {
    dataCollectionRuleId: dcr.id
    description: 'Syslog collector -> ${workspaceName}'
  }
}]

// ---------------------------------------------------------------------------
// Diagnostic settings -> central workspace.
// (VNet flow logs are normally owned by the platform team at VNet scope.)
// ---------------------------------------------------------------------------
resource nsgDiag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = if (enableDiagnosticSettings) {
  name: 'diag-to-law'
  scope: nsg
  properties: {
    workspaceId: workspaceId
    logs: [
      { category: 'NetworkSecurityGroupEvent', enabled: true }
      { category: 'NetworkSecurityGroupRuleCounter', enabled: true }
    ]
  }
}

resource vmDiag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = [for (inst, i) in instances: if (enableDiagnosticSettings) {
  name: 'diag-to-law'
  scope: vm[i]
  properties: {
    workspaceId: workspaceId
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}]

resource nicDiag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = [for (inst, i) in instances: if (enableDiagnosticSettings) {
  name: 'diag-to-law'
  scope: nic[i]
  properties: {
    workspaceId: workspaceId
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}]

resource lbDiag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = if (enableDiagnosticSettings && lbEnabled) {
  name: 'diag-to-law'
  scope: lb
  properties: {
    workspaceId: workspaceId
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}

// ---------------------------------------------------------------------------
// Log archive: private Blob Storage, Cool tier, identity-only access.
//   VM Premium SSD (/var/log/remote) -> last localLogRetentionDays
//   Blob Storage                      -> every rotated file, deleted after
//                                        blobRetentionDays by lifecycle policy
// ---------------------------------------------------------------------------
resource archive 'Microsoft.Storage/storageAccounts@2023-05-01' = if (enableBlobArchive) {
  name: enableBlobArchive ? archiveAccountName : 'stunused'
  location: location
  tags: union(tags, { Role: 'syslog-archive' })
  kind: 'StorageV2'
  sku: { name: 'Standard_${archiveReplicationType}' }
  properties: {
    accessTier: 'Cool' // 30-day Cool minimum == 30-day retention: no early-deletion charge
    // MCSB: identity-only access, private only, TLS 1.2+, no anonymous blobs.
    allowSharedKeyAccess: false
    defaultToOAuthAuthentication: true
    publicNetworkAccess: 'Disabled'
    allowBlobPublicAccess: false
    supportsHttpsTrafficOnly: true
    minimumTlsVersion: 'TLS1_2'
    allowCrossTenantReplication: false
    isLocalUserEnabled: false
    isSftpEnabled: false
    encryption: {
      requireInfrastructureEncryption: true
      keySource: 'Microsoft.Storage'
      services: {
        blob: { enabled: true, keyType: 'Account' }
        file: { enabled: true, keyType: 'Account' }
      }
    }
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'AzureServices'
    }
  }
}

resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' = if (enableBlobArchive) {
  parent: archive
  name: 'default'
  properties: {
    deleteRetentionPolicy: { enabled: true, days: archiveSoftDeleteDays }
    containerDeleteRetentionPolicy: { enabled: true, days: archiveSoftDeleteDays }
  }
}

resource container 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = if (enableBlobArchive) {
  parent: blobService
  name: archiveContainerName
  properties: {
    publicAccess: 'None'
  }
}

// Optional WORM: blobs cannot be changed or deleted until they are this old.
// Left unlocked - lock it manually once you are happy; it cannot be shortened.
resource immutability 'Microsoft.Storage/storageAccounts/blobServices/containers/immutabilityPolicies@2023-05-01' = if (enableBlobArchive && archiveImmutable) {
  parent: container
  name: 'default'
  properties: {
    immutabilityPeriodSinceCreationInDays: blobRetentionDays
    allowProtectedAppendWritesAll: false
  }
}

// Retention: delete archived logs blobRetentionDays after upload.
resource lifecycle 'Microsoft.Storage/storageAccounts/managementPolicies@2023-05-01' = if (enableBlobArchive) {
  parent: archive
  name: 'default'
  dependsOn: [container]
  properties: {
    policy: {
      rules: [
        {
          name: 'syslog-retention'
          enabled: true
          type: 'Lifecycle'
          definition: {
            filters: {
              blobTypes: ['blockBlob']
              prefixMatch: ['${archiveContainerName}/']
            }
            actions: {
              baseBlob: {
                delete: { daysAfterCreationGreaterThan: blobRetentionDays }
              }
            }
          }
        }
      ]
    }
  }
}

// Least privilege: write access on the archive container only.
resource archiveWriter 'Microsoft.Authorization/roleAssignments@2022-04-01' = [for (inst, i) in instances: if (enableBlobArchive) {
  name: guid(container.id, inst.name, roleBlobDataContributor)
  scope: container
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleBlobDataContributor)
    principalId: vm[i].identity.principalId
    principalType: 'ServicePrincipal'
  }
}]

// Private endpoint. Most CAF landing zones create the privatelink DNS record
// through the Deploy-Private-DNS-Zones policy; set blobPrivateDnsZoneId only
// if yours does not. A policy-created zone group is a separate child resource,
// so redeploying this template does not remove it.
resource archivePe 'Microsoft.Network/privateEndpoints@2024-05-01' = if (enableBlobArchive) {
  name: 'pep-${archiveAccountName}-blob'
  location: location
  tags: tags
  properties: {
    subnet: { id: privateEndpointSubnetId }
    customNetworkInterfaceName: 'nic-pep-${archiveAccountName}-blob'
    privateLinkServiceConnections: [
      {
        name: 'psc-${archiveAccountName}-blob'
        properties: {
          privateLinkServiceId: archive.id
          groupIds: ['blob']
        }
      }
    ]
  }
}

resource archivePeDns 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2024-05-01' = if (enableBlobArchive && !empty(blobPrivateDnsZoneId)) {
  parent: archivePe
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      {
        name: 'privatelink-blob'
        properties: { privateDnsZoneId: blobPrivateDnsZoneId }
      }
    ]
  }
}

// Audit who wrote or deleted archived logs.
resource archiveDiag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = if (enableBlobArchive && enableDiagnosticSettings) {
  name: 'diag-to-law'
  scope: blobService
  properties: {
    workspaceId: workspaceId
    logs: [
      { category: 'StorageWrite', enabled: true }
      { category: 'StorageDelete', enabled: true }
    ]
  }
}

// ---------------------------------------------------------------------------
// Outputs
// ---------------------------------------------------------------------------
output vmNames string[] = [for inst in instances: inst.name]
output vmIds string[] = [for (inst, i) in instances: vm[i].id]
output principalIds string[] = [for (inst, i) in instances: vm[i].identity.principalId]
output privateIps string[] = [for (inst, i) in instances: nic[i].properties.ipConfigurations[0].properties.privateIPAddress]
output asgId string = asg.id
output dcrId string = dcrEnabled ? dcr.id : ''

@description('LB frontend if present, otherwise the first VM.')
output syslogEndpointIp string = lbEnabled
  ? lb!.properties.frontendIPConfigurations[0].properties.privateIPAddress
  : nic[0].properties.ipConfigurations[0].properties.privateIPAddress

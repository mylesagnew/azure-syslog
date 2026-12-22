// ===========================================================================
// azure-syslog - Bicep edition for manual deployment
//
// Same collector as ../terraform: Ubuntu 26.04 rsyslog VM(s) in an existing
// Landing Zone subnet, AMA + DCR to the central workspace, private Blob
// archive, optional internal LB, Private DNS records and Key Vault TLS.
//
// Deploy at subscription scope into the WORKLOAD subscription:
//   az deployment sub create --location <region> \
//     --template-file bicep/main.bicep --parameters bicep/main.bicepparam
// Existing resources in the network, DNS, management and Key Vault
// subscriptions are reached with cross-subscription module scopes.
// See bicep/README.md for the step-by-step guide.
// ===========================================================================
targetScope = 'subscription'

// ===========================================================================
// Subscriptions (empty = the workload subscription this deployment runs in)
// ===========================================================================
@description('Subscription containing the target VNet/subnet. Empty = workload subscription.')
param networkSubscriptionId string = ''

@description('Connectivity subscription containing the Private DNS zone. Empty = workload subscription.')
param dnsSubscriptionId string = ''

@description('Management subscription containing Log Analytics / Sentinel. Empty = workload subscription.')
param managementSubscriptionId string = ''

// ===========================================================================
// Naming & tagging (CAF: <type>-<workload>-<env>-<region>-<instance>)
// ===========================================================================
@description('Azure region for the collector.')
param location string = 'australiaeast'

@description('Short region code used in names (e.g. aue, ause, eus2).')
param locationShort string = 'aue'

@description('Environment code used in names (prd, nonprd, dev, tst). 2-8 lowercase alphanumerics.')
@minLength(2)
@maxLength(8)
param environment string = 'prd'

@description('Workload code used in names.')
param workload string = 'syslog'

@description('Value for the LandingZone tag (e.g. platform-management, corp).')
param landingZoneName string

@description('Organisation tags. Must include Owner and CostCenter; merged over the standard tags.')
param tags object

@description('DataClassification tag. Syslog commonly carries security-relevant data.')
param dataClassification string = 'Confidential'

// ===========================================================================
// Resource group
// ===========================================================================
@description('true = create a dedicated RG; false = deploy into an existing shared-services RG.')
param createResourceGroup bool = true

@description('RG name. Required when createResourceGroup = false; otherwise overrides the generated name.')
param resourceGroupName string = ''

// ===========================================================================
// Networking (existing Landing Zone resources)
// ===========================================================================
@description('Existing VNet (hub shared-services subnet or a management spoke).')
param vnetName string

@description('Resource group of the existing VNet.')
param vnetResourceGroupName string

@description('Existing subnet for the collector NICs (and the internal LB frontend).')
param subnetName string

@description('Optional static private IPs, one per VM in order. Empty = dynamic allocation.')
param privateIpAddresses array = []

@description('CIDRs allowed to send syslog (UDP/TCP 514, TLS 6514). Keep to Landing Zone ranges; 0.0.0.0/0 is refused.')
@minLength(1)
param syslogAllowedSourceCidrs array

@description('CIDRs allowed to SSH (normally only the AzureBastionSubnet prefix).')
param sshAllowedSourceCidrs array = []

@description('Front the collectors with a zone-redundant internal Standard LB (recommended when vmCount > 1).')
param enableInternalLoadBalancer bool = false

@description('Optional static frontend IP for the internal LB. Empty = dynamic.')
param lbPrivateIpAddress string = ''

@description('Attach a Standard public IP for SSH ONLY when no Bastion is available. Syslog is never exposed publicly.')
param enablePublicIp bool = false

@description('Public CIDRs allowed to SSH when enablePublicIp = true.')
param publicIpSshAllowedCidrs array = []

// ===========================================================================
// Private DNS (connectivity subscription)
// ===========================================================================
@description('Existing Private DNS zone for the A records (e.g. internal.contoso.com). Empty = skip records.')
param privateDnsZoneName string = ''

@description('Resource group of the Private DNS zone.')
param privateDnsZoneResourceGroupName string = ''

@description('A record name for the collector endpoint.')
param dnsRecordName string = 'syslog'

// ===========================================================================
// Compute
// ===========================================================================
@description('Number of collectors. They are spread across zones.')
@minValue(1)
@maxValue(5)
param vmCount int = 1

@description('VM SKU. D2as_v5/D2s_v5 for steady ingest; B2s_v2 only for low, bursty volumes.')
param vmSize string = 'Standard_D2as_v5'

@description('Availability Zones to spread VMs across. Empty = Availability Set instead.')
param zones array = ['1', '2', '3']

@description('Ubuntu 26.04 LTS Gen2 marketplace image. For Ubuntu Pro use ubuntuPro instead of changing the SKU.')
param sourceImage object = {
  publisher: 'Canonical'
  offer: 'ubuntu-26_04-lts'
  sku: 'server'
  version: 'latest'
}

@description('In-place Ubuntu Pro upgrade: licence type UBUNTU_PRO (billed per VM hour) and Ansible runs pro auto-attach.')
param ubuntuPro bool = false

@description('Ubuntu Pro services to make sure are enabled after attach.')
param ubuntuProServices array = ['esm-infra', 'esm-apps', 'livepatch']

@description('Minimum Ubuntu point release the playbook accepts, e.g. 26.04.1.')
param requiredUbuntuRelease string = '26.04.1'

@description('Local admin user (SSH key only).')
param adminUsername string = 'azureadmin'

@description('SSH public key content (not a path).')
param adminSshPublicKey string

@description('Private key path on the machine you run bastion_push from (only used in output commands).')
param sshPrivateKeyPath string = '~/.ssh/syslog_admin'

param osDiskType string = 'Premium_LRS'
param osDiskSizeGb int = 64

@description('Premium SSD log disk for /var/log/remote. 0 = OS disk (not recommended).')
@minValue(0)
param dataDiskSizeGb int = 64

param dataDiskType string = 'Premium_LRS'

@description('Encrypt temp disk, caches and data in transit to storage (requires the EncryptionAtHost feature on the subscription).')
param encryptionAtHostEnabled bool = true

@description('Optional Disk Encryption Set ID (customer-managed key) for OS and data disks. Empty = platform-managed keys.')
param diskEncryptionSetId string = ''

param acceleratedNetworkingEnabled bool = true

@description('Install AADSSHLoginForLinux so admins sign in with Entra ID through Bastion.')
param enableEntraSshLogin bool = false

@description('Entra groups granted Virtual Machine Administrator Login on the collectors.')
param entraAdminGroupObjectIds array = []

@description('Allow unattended-upgrades to reboot. Keep false for single-VM deployments.')
param unattendedUpgradesAutoReboot bool = false

param unattendedUpgradesRebootTime string = '03:30'

// ===========================================================================
// Configuration management
// ===========================================================================
@description('''How Ansible is run:
  cse          - the playbook is shipped through the Custom Script Extension and runs locally on the VM. Needs ansibleBootstrapTemplate (scripts/build-bootstrap.sh).
  bastion_push - infrastructure only; then run scripts/ansible-push-via-bastion.sh yourself with the ansibleExtraVars output.
  none         - infrastructure only; run Ansible yourself.''')
@allowed(['cse', 'bastion_push', 'none'])
param ansibleMode string = 'cse'

@description('CSE mode: the bootstrap script produced by bicep/scripts/build-bootstrap.sh (ansible/ bundle embedded, vars filled in here).')
@secure()
param ansibleBootstrapTemplate string = ''

@description('CSE mode: install a weekly systemd timer that re-applies the playbook to correct drift.')
param ansibleReconvergeWeekly bool = true

@description('Existing Azure Bastion host (used for outputs and bastion_push).')
param bastionName string = ''

param bastionResourceGroupName string = ''

@description('Subscription of the Bastion host. Empty = dnsSubscriptionId, then workload.')
param bastionSubscriptionId string = ''

// ===========================================================================
// rsyslog behaviour (passed to Ansible)
// ===========================================================================
@description('Open TLS syslog on TCP/6514.')
param enableTls bool = true

@description('keyvault = VM reads a PEM certificate from Key Vault with its managed identity; selfsigned = generated on the VM.')
@allowed(['keyvault', 'selfsigned'])
param tlsCertificateSource string = 'selfsigned'

@description('rsyslog gtls authMode for 6514.')
@allowed(['anon', 'x509/certvalid', 'x509/name'])
param tlsAuthMode string = 'anon'

@description('PEM certificate(s) of the CA that issued your senders\' client certificates. Required when tlsAuthMode is x509/certvalid or x509/name. Certificates only, never a private key.')
param tlsClientCaPem string = ''

@description('Client certificate names allowed to connect (DNS SAN or CN; *.example.com is allowed). Required when tlsAuthMode = x509/name, and only used then.')
param tlsPermittedPeers array = []

@description('Resource ID of the existing Landing Zone Key Vault (needed when tlsCertificateSource = keyvault).')
param keyVaultId string = ''

@description('rbac (role on the single secret - preferred) or access_policy for legacy vaults.')
@allowed(['rbac', 'access_policy'])
param keyVaultAuthorization string = 'rbac'

@description('Key Vault certificate name. It must already exist (see README) and its secret must be application/x-pem-file.')
param tlsKeyvaultCertificateName string = 'syslog-collector-tls'

@description('Forward received remote events to the local Azure Monitor Agent (-> Log Analytics / Sentinel).')
param rsyslogForwardToAma bool = true

@description('Extra downstream forwarders (SIEM, second collector). Each item: { name, target, port, protocol: udp|tcp, tls?: bool, permitted_peer?: string, filter?: string }.')
param rsyslogForwardTargets array = []

@description('Days of remote logs kept on the VM log disk. Older files are removed only once confirmed in Blob Storage.')
@minValue(1)
@maxValue(90)
param localLogRetentionDays int = 7

@description('On-disk format for remote logs.')
@allowed(['traditional', 'rfc5424', 'json'])
param remoteLogFormat string = 'traditional'

// ===========================================================================
// Monitoring / Sentinel (management subscription)
// ===========================================================================
@description('Existing Log Analytics workspace (Sentinel-enabled if you use Sentinel).')
param logAnalyticsWorkspaceName string

param logAnalyticsWorkspaceResourceGroupName string

@description('Install the Azure Monitor Agent extension.')
param enableAma bool = true

@description('Create a Data Collection Rule sending Syslog to the workspace and associate it with the VMs.')
param enableDcr bool = true

@description('Facilities sent to the Syslog table. Do not overlap with dcrCefFacilities.')
param dcrSyslogFacilities array = ['auth', 'authpriv', 'cron', 'daemon', 'kern', 'syslog', 'user', 'local0', 'local1', 'local2', 'local3', 'local5', 'local6', 'local7']

@description('Severities collected. Dropping Debug/Info is the biggest Log Analytics cost lever.')
param dcrSyslogLogLevels array = ['Notice', 'Warning', 'Error', 'Critical', 'Alert', 'Emergency']

@description('Facilities parsed as CEF into CommonSecurityLog (Sentinel CEF via AMA). Empty = no CEF stream.')
param dcrCefFacilities array = []

@description('Send NSG logs and platform metrics (VM, NIC, LB, archive blob) to the workspace.')
param enableDiagnosticSettings bool = true

// ===========================================================================
// Blob Storage archive (bulk retention)
// ===========================================================================
@description('Upload every rotated log file to a private Blob Storage account (Cool tier).')
param enableBlobArchive bool = true

@description('Days archived logs are kept in Blob Storage before the lifecycle policy deletes them.')
@minValue(1)
param blobRetentionDays int = 30

@description('Override the generated archive account name (3-24 lowercase letters/digits, globally unique).')
param archiveStorageAccountName string = ''

param archiveContainerName string = 'syslog-archive'

@description('ZRS keeps the archive available through a zone outage; GZRS adds a paired region.')
@allowed(['LRS', 'ZRS', 'GRS', 'GZRS', 'RAGRS', 'RAGZRS'])
param archiveReplicationType string = 'ZRS'

@description('Blob/container soft delete days.')
@minValue(1)
@maxValue(365)
param archiveSoftDeleteDays int = 7

@description('Time-based WORM retention on the container for blobRetentionDays (unlocked; lock it manually once confirmed).')
param archiveImmutable bool = false

@description('Subnet (same VNet) for the archive private endpoint. Empty = the collector subnet.')
param privateEndpointSubnetName string = ''

@description('Resource ID of privatelink.blob.core.windows.net. Empty = rely on the Landing Zone DNS policy.')
param blobPrivateDnsZoneId string = ''

// ===========================================================================
// Locals
// ===========================================================================
var workloadSub = subscription().subscriptionId
var networkSub = empty(networkSubscriptionId) ? workloadSub : networkSubscriptionId
var dnsSub = empty(dnsSubscriptionId) ? workloadSub : dnsSubscriptionId
var managementSub = empty(managementSubscriptionId) ? workloadSub : managementSubscriptionId
var bastionSub = !empty(bastionSubscriptionId) ? bastionSubscriptionId : dnsSub

var suffix = '${workload}-${environment}-${locationShort}'
var rgBaseName = empty(resourceGroupName) ? 'rg-${suffix}-001' : resourceGroupName

var environmentLong = {
  prd: 'Production'
  nonprd: 'Non-Production'
  dev: 'Development'
  tst: 'Test'
  uat: 'UAT'
}[?environment] ?? environment

var allTags = union({
  Environment: environmentLong
  Workload: workload
  LandingZone: landingZoneName
  DataClassification: dataClassification
  Criticality: environment == 'prd' ? 'High' : 'Medium'
  ManagedBy: 'Bicep'
  Repository: 'azure-syslog'
}, tags)

var lbEnabled = enableInternalLoadBalancer
var sshCidrs = union(sshAllowedSourceCidrs, enablePublicIp ? publicIpSshAllowedCidrs : [])
var kvTls = enableTls && tlsCertificateSource == 'keyvault'
var tlsClientAuth = enableTls && tlsAuthMode != 'anon'
var dnsEnabled = !empty(privateDnsZoneName)
var tlsCn = dnsEnabled ? '${dnsRecordName}.${privateDnsZoneName}' : dnsRecordName

// Key Vault ID: /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.KeyVault/vaults/<name>
var kvParts = split(keyVaultId, '/')
var keyVaultName = empty(keyVaultId) ? '' : kvParts[8]

var subnetId = resourceId(networkSub, vnetResourceGroupName, 'Microsoft.Network/virtualNetworks/subnets', vnetName, subnetName)
var privateEndpointSubnetId = empty(privateEndpointSubnetName)
  ? subnetId
  : resourceId(networkSub, vnetResourceGroupName, 'Microsoft.Network/virtualNetworks/subnets', vnetName, privateEndpointSubnetName)

// Deterministic per subscription + RG, so redeploys keep the same account.
var archiveAccountName = !enableBlobArchive
  ? ''
  : (!empty(archiveStorageAccountName)
      ? archiveStorageAccountName
      : take(toLower(replace(replace('st${workload}${environment}${locationShort}${take(uniqueString(workloadSub, rgBaseName), 4)}', '-', ''), '_', '')), 24))

// ---------------------------------------------------------------------------
// Cross-parameter checks (the Terraform preconditions). Any failure stops the
// deployment before a resource is created: the RG name depends on them.
// ---------------------------------------------------------------------------
var guardErrors = filter([
  !createResourceGroup && empty(resourceGroupName) ? 'resourceGroupName is required when createResourceGroup = false.' : ''
  kvTls && empty(keyVaultId) ? 'keyVaultId is required when tlsCertificateSource = keyvault.' : ''
  tlsClientAuth && !contains(tlsClientCaPem, '-----BEGIN CERTIFICATE-----') ? 'tlsClientCaPem (PEM CA certificate) is required when tlsAuthMode is x509/certvalid or x509/name.' : ''
  contains(tlsClientCaPem, 'PRIVATE KEY') ? 'tlsClientCaPem must hold certificates only, not a private key.' : ''
  enableTls && tlsAuthMode == 'x509/name' && empty(tlsPermittedPeers) ? 'tlsPermittedPeers is required when tlsAuthMode = x509/name.' : ''
  enableTls && tlsAuthMode != 'x509/name' && !empty(tlsPermittedPeers) ? 'tlsPermittedPeers only works with tlsAuthMode = x509/name.' : ''
  ansibleMode == 'bastion_push' && (empty(bastionName) || empty(bastionResourceGroupName) || empty(sshAllowedSourceCidrs)) ? 'bastion_push needs bastionName, bastionResourceGroupName and the AzureBastionSubnet CIDR in sshAllowedSourceCidrs.' : ''
  ansibleMode == 'cse' && empty(ansibleBootstrapTemplate) ? 'ansibleMode = cse needs ansibleBootstrapTemplate: run bicep/scripts/build-bootstrap.sh first.' : ''
  enablePublicIp && empty(publicIpSshAllowedCidrs) ? 'enablePublicIp = true requires publicIpSshAllowedCidrs (SSH is never opened to the internet).' : ''
  !empty(privateIpAddresses) && length(privateIpAddresses) != vmCount ? 'privateIpAddresses must be empty or have exactly vmCount entries.' : ''
  !empty(intersection(dcrSyslogFacilities, dcrCefFacilities)) ? 'dcrSyslogFacilities and dcrCefFacilities must not overlap (duplicate ingestion).' : ''
  contains(syslogAllowedSourceCidrs, '0.0.0.0/0') || contains(sshAllowedSourceCidrs, '0.0.0.0/0') ? '0.0.0.0/0 is not allowed in syslogAllowedSourceCidrs or sshAllowedSourceCidrs.' : ''
  !contains(tags, 'Owner') || !contains(tags, 'CostCenter') ? 'tags must contain at least Owner and CostCenter.' : ''
  dnsEnabled && empty(privateDnsZoneResourceGroupName) ? 'privateDnsZoneResourceGroupName is required when privateDnsZoneName is set.' : ''
], e => !empty(e))

var rgName = empty(guardErrors) ? rgBaseName : fail(join(guardErrors, ' | '))

// Everything Ansible needs from the infrastructure layer. No secrets in here.
// Keys match the Terraform ansible_vars so the same playbook runs unchanged.
var ansibleVars = {
  required_ubuntu_release: requiredUbuntuRelease
  baseline_ubuntu_pro: ubuntuPro
  baseline_ubuntu_pro_services: ubuntuProServices
  syslog_allowed_source_cidrs: syslogAllowedSourceCidrs
  baseline_ssh_allowed_cidrs: sshCidrs
  baseline_unattended_reboot: unattendedUpgradesAutoReboot
  baseline_unattended_reboot_time: unattendedUpgradesRebootTime
  rsyslog_tls_enabled: enableTls
  rsyslog_tls_source: tlsCertificateSource
  rsyslog_tls_auth_mode: tlsAuthMode
  rsyslog_tls_client_ca_pem: tlsClientAuth ? tlsClientCaPem : ''
  rsyslog_tls_permitted_peers: tlsPermittedPeers
  rsyslog_tls_keyvault_name: keyVaultName
  rsyslog_tls_keyvault_secret_name: tlsKeyvaultCertificateName
  rsyslog_tls_selfsigned_cn: tlsCn
  rsyslog_lb_probe_enabled: lbEnabled
  rsyslog_forward_to_ama: enableAma && enableDcr && rsyslogForwardToAma
  rsyslog_forward_targets: rsyslogForwardTargets
  rsyslog_remote_retention_days: localLogRetentionDays
  syslog_archive_enabled: enableBlobArchive
  syslog_archive_account: archiveAccountName
  syslog_archive_container: archiveContainerName
  rsyslog_remote_file_format: remoteLogFormat
  syslog_data_disk_lun: dataDiskSizeGb > 0 ? 0 : null
}

// ===========================================================================
// Resource group + existing workspace
// ===========================================================================
resource rgNew 'Microsoft.Resources/resourceGroups@2024-03-01' = if (createResourceGroup) {
  name: rgName
  location: location
  tags: allTags
}

resource law 'Microsoft.OperationalInsights/workspaces@2023-09-01' existing = {
  name: logAnalyticsWorkspaceName
  scope: resourceGroup(managementSub, logAnalyticsWorkspaceResourceGroupName)
}

// ===========================================================================
// Collector infrastructure (workload RG)
// ===========================================================================
module collector 'modules/collector.bicep' = {
  name: 'syslog-collector-${suffix}'
  scope: resourceGroup(rgName)
  dependsOn: [rgNew]
  params: {
    location: location
    suffix: suffix
    tags: allTags
    subnetId: subnetId
    privateIpAddresses: privateIpAddresses
    syslogAllowedSourceCidrs: syslogAllowedSourceCidrs
    sshCidrs: sshCidrs
    enableTls: enableTls
    lbEnabled: lbEnabled
    lbPrivateIpAddress: lbPrivateIpAddress
    enablePublicIp: enablePublicIp
    vmCount: vmCount
    vmSize: vmSize
    zones: zones
    sourceImage: sourceImage
    ubuntuPro: ubuntuPro
    adminUsername: adminUsername
    adminSshPublicKey: adminSshPublicKey
    osDiskType: osDiskType
    osDiskSizeGb: osDiskSizeGb
    dataDiskSizeGb: dataDiskSizeGb
    dataDiskType: dataDiskType
    encryptionAtHostEnabled: encryptionAtHostEnabled
    diskEncryptionSetId: diskEncryptionSetId
    acceleratedNetworkingEnabled: acceleratedNetworkingEnabled
    enableEntraSshLogin: enableEntraSshLogin
    entraAdminGroupObjectIds: entraAdminGroupObjectIds
    enableAma: enableAma
    enableDcr: enableDcr
    workspaceId: law.id
    workspaceLocation: law.location
    workspaceName: logAnalyticsWorkspaceName
    dcrSyslogFacilities: dcrSyslogFacilities
    dcrSyslogLogLevels: dcrSyslogLogLevels
    dcrCefFacilities: dcrCefFacilities
    enableDiagnosticSettings: enableDiagnosticSettings
    enableBlobArchive: enableBlobArchive
    archiveAccountName: archiveAccountName
    archiveContainerName: archiveContainerName
    archiveReplicationType: archiveReplicationType
    archiveSoftDeleteDays: archiveSoftDeleteDays
    archiveImmutable: archiveImmutable
    blobRetentionDays: blobRetentionDays
    privateEndpointSubnetId: privateEndpointSubnetId
    blobPrivateDnsZoneId: blobPrivateDnsZoneId
  }
}

// ===========================================================================
// Key Vault access for the TLS certificate (Key Vault's own subscription/RG)
// ===========================================================================
module keyVaultAccess 'modules/keyvault-access.bicep' = if (kvTls) {
  name: 'syslog-kv-access-${suffix}'
  scope: resourceGroup(kvTls ? kvParts[2] : workloadSub, kvTls ? kvParts[4] : rgName)
  params: {
    keyVaultName: keyVaultName
    secretName: tlsKeyvaultCertificateName
    authorization: keyVaultAuthorization
    principalIds: collector.outputs.principalIds
  }
}

// ===========================================================================
// Private DNS records (connectivity subscription)
// ===========================================================================
module dns 'modules/dns-records.bicep' = if (dnsEnabled) {
  name: 'syslog-dns-${suffix}'
  scope: resourceGroup(dnsSub, dnsEnabled ? privateDnsZoneResourceGroupName : rgName)
  params: {
    zoneName: privateDnsZoneName
    endpointRecordName: dnsRecordName
    endpointIp: collector.outputs.syslogEndpointIp
    vmNames: collector.outputs.vmNames
    vmIps: collector.outputs.privateIps
  }
}

// ===========================================================================
// Ansible through the Custom Script Extension (runs last)
// ===========================================================================
module ansible 'modules/ansible-cse.bicep' = if (ansibleMode == 'cse') {
  name: 'syslog-ansible-${suffix}'
  scope: resourceGroup(rgName)
  dependsOn: [keyVaultAccess]
  params: {
    location: location
    tags: allTags
    vmNames: collector.outputs.vmNames
    bootstrapTemplate: ansibleBootstrapTemplate
    varsJson: string(ansibleVars)
    reconvergeWeekly: ansibleReconvergeWeekly
  }
}

// ===========================================================================
// Outputs
// ===========================================================================
output resourceGroupName string = rgName

@description('IP that syslog senders should target (LB frontend, or the first VM).')
output syslogEndpointIp string = collector.outputs.syslogEndpointIp

@description('Recommended DNS name for senders.')
output syslogDnsName string = dnsEnabled ? '${dnsRecordName}.${privateDnsZoneName}' : '${dnsRecordName}.<your-private-zone>'

@description('Private IP of each collector VM.')
output collectorPrivateIps object = toObject(range(0, vmCount), i => collector.outputs.vmNames[i], i => collector.outputs.privateIps[i])

output collectorVmIds array = collector.outputs.vmIds

@description('System-assigned managed identity object IDs.')
output collectorPrincipalIds object = toObject(range(0, vmCount), i => collector.outputs.vmNames[i], i => collector.outputs.principalIds[i])

@description('Reference this ASG in hub firewall / subnet NSG rules.')
output applicationSecurityGroupId string = collector.outputs.asgId

output dataCollectionRuleId string = collector.outputs.dcrId

@description('SSH via Bastion native client (Standard/Premium SKU).')
output bastionSshCommands object = empty(bastionName) ? {} : toObject(range(0, vmCount), i => collector.outputs.vmNames[i], i => join([
  'az network bastion ssh'
  '--name ${bastionName}'
  '--resource-group ${bastionResourceGroupName}'
  '--subscription ${bastionSub}'
  '--target-resource-id ${collector.outputs.vmIds[i]}'
  '--auth-type ${enableEntraSshLogin ? 'AAD' : 'ssh-key --username ${adminUsername} --ssh-key ${sshPrivateKeyPath}'}'
], ' '))

@description('Run from a host inside syslogAllowedSourceCidrs.')
output testCommands object = {
  udp: 'logger --server ${collector.outputs.syslogEndpointIp} --port 514 --udp \'lz-syslog-test udp\''
  tcp: 'logger --server ${collector.outputs.syslogEndpointIp} --port 514 --tcp \'lz-syslog-test tcp\''
  tls: enableTls ? 'openssl s_client -connect ${collector.outputs.syslogEndpointIp}:6514 -brief </dev/null' : 'TLS disabled'
  nc_udp: 'echo \'<134>lz-syslog-test nc-udp\' | nc -u -w1 ${collector.outputs.syslogEndpointIp} 514'
  kql: 'Syslog | where TimeGenerated > ago(30m) | where SyslogMessage has \'lz-syslog-test\' | project TimeGenerated, HostName, HostIP, Facility, SeverityLevel, SyslogMessage'
}

@description('Inputs for running Ansible yourself (bastion_push / none): save as ansible/terraform-vars.json.')
output ansibleExtraVars object = ansibleVars

output ansibleBootstrapLog string = ansibleMode == 'cse' ? '/var/log/syslog-lz-bootstrap.log on each collector' : ''

@description('Private Blob Storage account holding the log archive.')
output archiveStorageAccount object = enableBlobArchive ? {
  name: archiveAccountName
  container: archiveContainerName
  blob_retention: '${blobRetentionDays} days (lifecycle policy)'
  local_ssd: '${localLogRetentionDays} days on /var/log/remote'
  layout: '<container>/<collector-vm>/<sender-ip>/<rotated-file>.gz'
} : {}

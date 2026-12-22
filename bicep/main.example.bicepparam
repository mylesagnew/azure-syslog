// Copy to main.bicepparam (git-ignored) and adjust to your Landing Zone.
//   cp bicep/main.example.bicepparam bicep/main.bicepparam
// The SSH public key is read from the environment:
//   export SYSLOG_ADMIN_SSH_PUBLIC_KEY="$(cat ~/.ssh/syslog_admin.pub)"
// For ansibleMode = 'cse', build the bootstrap first:
//   bicep/scripts/build-bootstrap.sh
using './main.bicep'

// --- Subscriptions -----------------------------------------------------------
// The deployment itself runs in the WORKLOAD subscription (az account set / --subscription).
param networkSubscriptionId = '22222222-2222-2222-2222-222222222222' // connectivity (hub VNet)
param dnsSubscriptionId = '22222222-2222-2222-2222-222222222222' // connectivity (Private DNS zones)
param managementSubscriptionId = '33333333-3333-3333-3333-333333333333' // management (Log Analytics / Sentinel)

// --- Naming & tags -----------------------------------------------------------
param location = 'australiaeast'
param locationShort = 'aue'
param environment = 'prd'
param workload = 'syslog'
param landingZoneName = 'platform-connectivity'

param tags = {
  Owner: 'platform-team@contoso.com'
  CostCenter: 'IT-1234'
  Project: 'central-logging'
}

param createResourceGroup = true
// param resourceGroupName = 'rg-sharedsvc-prd-aue-001'   // set + createResourceGroup = false to reuse

// --- Network (existing) ------------------------------------------------------
param vnetName = 'vnet-hub-prd-aue-001'
param vnetResourceGroupName = 'rg-connectivity-prd-aue-001'
param subnetName = 'snet-sharedsvc-prd-aue-001'
// param privateIpAddresses = ['10.0.4.10', '10.0.4.11']

// Only these ranges may send syslog (spokes, on-prem via ER/VPN, NVAs).
param syslogAllowedSourceCidrs = [
  '10.0.0.0/16' // hub
  '10.10.0.0/14' // landing zone spokes
  '172.16.0.0/16' // on-premises
]

// AzureBastionSubnet prefix - the only SSH source.
param sshAllowedSourceCidrs = ['10.0.1.0/26']

param vmCount = 2
param zones = ['1', '2', '3']
param enableInternalLoadBalancer = true
// param lbPrivateIpAddress = '10.0.4.9'

param enablePublicIp = false // keep false - Bastion is the access path

// --- Private DNS (existing, connectivity subscription) -----------------------
param privateDnsZoneName = 'internal.contoso.com'
param privateDnsZoneResourceGroupName = 'rg-dns-prd-aue-001'
param dnsRecordName = 'syslog'

// --- Bastion (existing) ------------------------------------------------------
param bastionName = 'bas-hub-prd-aue-001'
param bastionResourceGroupName = 'rg-connectivity-prd-aue-001'

// --- Compute -----------------------------------------------------------------
param vmSize = 'Standard_D2as_v5'
// Image defaults to Canonical:ubuntu-26_04-lts:server:latest; the playbook refuses anything older than this.
param ubuntuPro = false // true = in-place Ubuntu Pro upgrade (Livepatch, ESM); billed per VM hour
param requiredUbuntuRelease = '26.04.1'
param adminUsername = 'azureadmin'
param adminSshPublicKey = readEnvironmentVariable('SYSLOG_ADMIN_SSH_PUBLIC_KEY')
param dataDiskSizeGb = 64 // Premium SSD: holds localLogRetentionDays only
param encryptionAtHostEnabled = true
// param diskEncryptionSetId = '/subscriptions/.../diskEncryptionSets/des-prd-aue-001'
param enableEntraSshLogin = false
// param entraAdminGroupObjectIds = ['44444444-4444-4444-4444-444444444444']

// --- Ansible -----------------------------------------------------------------
param ansibleMode = 'cse' // cse | bastion_push | none
// Built by bicep/scripts/build-bootstrap.sh. Comment this out for bastion_push / none.
param ansibleBootstrapTemplate = loadTextContent('.build/bootstrap.sh')
param ansibleReconvergeWeekly = true

// --- TLS 6514 ----------------------------------------------------------------
param enableTls = true
param tlsCertificateSource = 'keyvault' // or 'selfsigned'
param tlsAuthMode = 'anon' // x509/certvalid or x509/name = senders need a client certificate
// param tlsClientCaPem = loadTextContent('client-ca.pem') // both x509 modes: CA that issued the client certificates
// param tlsPermittedPeers = ['fw01.internal.contoso.com']  // x509/name only
param keyVaultId = '/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/rg-sharedsvc-prd-aue-001/providers/Microsoft.KeyVault/vaults/kv-sharedsvc-prd-aue-01'
param keyVaultAuthorization = 'rbac'
param tlsKeyvaultCertificateName = 'syslog-collector-tls' // must already exist - see bicep/README.md

// --- rsyslog -----------------------------------------------------------------
param rsyslogForwardToAma = true
param remoteLogFormat = 'traditional' // traditional | rfc5424 | json
// param rsyslogForwardTargets = [
//   { name: 'siem', target: 'siem.internal.contoso.com', port: 6514, protocol: 'tcp', tls: true, permitted_peer: 'siem.internal.contoso.com' }
// ]

// --- Retention: 7 days on SSD, 30 days in Blob Storage -----------------------
param localLogRetentionDays = 7
param enableBlobArchive = true
param blobRetentionDays = 30
param archiveReplicationType = 'ZRS'
param archiveSoftDeleteDays = 7
param archiveImmutable = false // true = WORM for blobRetentionDays
// param privateEndpointSubnetName = 'snet-pep-prd-aue-001'   // default: collector subnet
// param blobPrivateDnsZoneId = '/subscriptions/2222.../privateDnsZones/privatelink.blob.core.windows.net'

// --- Monitoring / Sentinel (existing) ----------------------------------------
param logAnalyticsWorkspaceName = 'law-mgmt-prd-aue-001'
param logAnalyticsWorkspaceResourceGroupName = 'rg-management-prd-aue-001'
param enableAma = true
param enableDcr = true
param dcrSyslogLogLevels = ['Notice', 'Warning', 'Error', 'Critical', 'Alert', 'Emergency']
// param dcrCefFacilities = ['local4']   // firewalls/appliances sending CEF
param enableDiagnosticSettings = true

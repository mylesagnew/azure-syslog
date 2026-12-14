// ---------------------------------------------------------------------------
// Private DNS records in the connectivity subscription (terraform/dns.tf).
//   syslog.<zone>     -> LB frontend (or the only VM)  <- what senders use
//   vm-...-NN.<zone>  -> each collector, for admin / troubleshooting
// ---------------------------------------------------------------------------
param zoneName string
param endpointRecordName string
param endpointIp string
param vmNames string[]
param vmIps string[]

resource zone 'Microsoft.Network/privateDnsZones@2024-06-01' existing = {
  name: zoneName
}

resource endpoint 'Microsoft.Network/privateDnsZones/A@2024-06-01' = {
  parent: zone
  name: endpointRecordName
  properties: {
    ttl: 300
    aRecords: [{ ipv4Address: endpointIp }]
  }
}

resource instance 'Microsoft.Network/privateDnsZones/A@2024-06-01' = [for (n, i) in vmNames: {
  parent: zone
  name: n
  properties: {
    ttl: 300
    aRecords: [{ ipv4Address: vmIps[i] }]
  }
}]

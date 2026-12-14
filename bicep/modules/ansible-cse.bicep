// ---------------------------------------------------------------------------
// Ansible delivery through the Custom Script Extension (ansibleMode = cse).
//
// bicep/scripts/build-bootstrap.sh renders terraform/templates/bootstrap.sh.tftpl
// with the ansible/ tree embedded and three placeholders left in:
//   __VARS_JSON__ __REVISION__ __RECONVERGE__
// They are filled in here, and the script goes into the extension's protected
// settings (encrypted at rest). The VM runs ansible-playbook against itself.
// Any change to the playbook or the vars changes the revision, which re-runs
// the extension on the next deployment.
// ---------------------------------------------------------------------------
param location string
param tags object
param vmNames string[]

@secure()
param bootstrapTemplate string

param varsJson string
param reconvergeWeekly bool

var revision = uniqueString(bootstrapTemplate, varsJson)
var script = replace(replace(replace(bootstrapTemplate,
  '__VARS_JSON__', varsJson),
  '__REVISION__', revision),
  '__RECONVERGE__', reconvergeWeekly ? 'true' : 'false')

resource vm 'Microsoft.Compute/virtualMachines@2024-07-01' existing = [for n in vmNames: {
  name: n
}]

resource bootstrap 'Microsoft.Compute/virtualMachines/extensions@2024-07-01' = [for (n, i) in vmNames: {
  parent: vm[i]
  name: 'ansible-bootstrap'
  location: location
  tags: tags
  properties: {
    publisher: 'Microsoft.Azure.Extensions'
    type: 'CustomScript'
    typeHandlerVersion: '2.1'
    autoUpgradeMinorVersion: true
    forceUpdateTag: revision
    protectedSettings: {
      script: base64(script)
    }
  }
}]

output revision string = revision

# ARM edition (Azure portal deployment)

The same central syslog collector as [`../terraform`](../terraform) and
[`../bicep`](../bicep), packaged for people who deploy from the **Azure portal**
with no tools installed. The Ansible playbook is already inside the template, so
there is nothing to build or upload.

| File | What it is |
|---|---|
| `azuredeploy.json` | Subscription-scope ARM template. **Generated** from `bicep/main.bicep` by `build.sh`; do not edit by hand |
| `createUiDefinition.json` | Guided portal wizard: friendly fields, resource-ID checks, CIDR checks |
| `build.sh` | Regenerates `azuredeploy.json` (`--check` is what CI runs) |

Use **one** edition per deployment. Do not deploy Terraform, Bicep and ARM into
the same resource group.

## Deploy

[![Deploy to Azure (guided wizard)](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2Fmylesagnew%2Fazure-syslog%2Fmain%2Farm%2Fazuredeploy.json/createUIDefinitionUri/https%3A%2F%2Fraw.githubusercontent.com%2Fmylesagnew%2Fazure-syslog%2Fmain%2Farm%2FcreateUiDefinition.json)
**Guided wizard.** Six tabs (Basics, Network, Collectors, TLS, Monitoring,
Retention) that cover the common settings. Everything else keeps the template
defaults.

[![Deploy to Azure (all parameters)](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2Fmylesagnew%2Fazure-syslog%2Fmain%2Farm%2Fazuredeploy.json)
**All parameters.** The portal's standard form with every parameter (the same
ones as `bicep/main.example.bicepparam`). Lists and objects are typed as JSON,
for example `["10.0.0.0/16","172.16.0.0/16"]` or
`{"Owner":"platform-team@contoso.com","CostCenter":"IT-1234"}`.

> The wizard has not yet been tried in a live portal. If a tab misbehaves, use
> the **All parameters** button, which needs no wizard. You can test the wizard
> in the [createUiDefinition sandbox](https://portal.azure.com/?feature.customPortal=false#blade/Microsoft_Azure_CreateUIDef/SandboxBlade)
> by pasting in `createUiDefinition.json`.

No internet-facing GitHub access in your tenant? Download `azuredeploy.json`, then
in the portal open **Deploy a custom template > Build your own template in the
editor > Load file**.

## Before you start

No subscription, VNet or routing yet? Follow the
[portal guide from a new subscription](../docs/clickops-guide.md) instead.

These are the same prerequisites as the [main README](../README.md#prerequisites),
done once:

1. **Permissions.** The portal deploys as you. You need what that list asks for,
   plus `Microsoft.Resources/deployments/*` on the **workload subscription**,
   because this is a subscription-level deployment. *Contributor* on the
   subscription covers the deployment itself, but **not the role assignments the
   template creates**. Those also need *Role Based Access Control Administrator*:
   on the subscription if the template creates the resource group (on the
   resource group if it already exists), and on the Key Vault if you use a Key
   Vault certificate.
2. **Encryption at host.** Register it once per subscription (Cloud Shell or
   **Subscription > Preview features > EncryptionAtHost > Register**), or set
   *Encryption at host = No* in the wizard:
   ```bash
   az feature register --namespace Microsoft.Compute --name EncryptionAtHost
   az provider register -n Microsoft.Compute
   ```
3. **Key Vault certificate** (only if you choose *Key Vault certificate* on the
   TLS tab). It must exist **before** you deploy, and its secret must have content
   type `application/x-pem-file`. In the portal: **Key Vault > Certificates >
   Generate/Import**, with *Content Type* = **PEM**. Use your enterprise CA, or
   *Self-signed certificate* with subject `CN=syslog.<your-zone>` and the VM
   names as DNS names. Or from Cloud Shell, with
   [`bicep/kv-certificate-policy.json`](../bicep/kv-certificate-policy.json):
   ```bash
   az keyvault certificate create --vault-name <vault> --name syslog-collector-tls \
     --policy @bicep/kv-certificate-policy.json
   ```
4. **SSH key.** You need the public key. Create a key pair in Cloud Shell:
   `ssh-keygen -t ed25519 -f ~/.ssh/syslog_admin -C syslog-admin`, then
   `cat ~/.ssh/syslog_admin.pub`. Or use **SSH keys > Create** in the portal and
   download the private key.
5. **Egress** from the subnet through your hub firewall to the Ubuntu mirrors
   and the Azure Monitor endpoints (the main README lists them).

## Walkthrough (guided wizard)

1. **Basics.** Choose the **workload subscription** that will host the VMs and
   the **region**. If the portal also asks for a resource group, any value is
   fine: it is ignored by this subscription-level template, which uses the
   *Resource group* choice further down. Fill in the naming codes, the
   Landing Zone name and the Owner / CostCenter tags.
2. **Network.** Paste the collector **subnet resource ID**. Find it at
   **Virtual network > Subnets > (subnet) > Subnet ID**, or in the VNet's
   JSON view. Then enter the CIDRs allowed to send syslog (comma-separated, never
   `0.0.0.0/0`) and the AzureBastionSubnet prefix for SSH. Add the Private DNS
   zone and Bastion resource IDs if you have them (each resource's
   **JSON view > Resource ID**). They can be in other subscriptions.
3. **Collectors.** Choose the number of VMs, the size, availability zones or an
   availability set, the admin user and the SSH public key.
4. **TLS.** Choose *Self-signed on the VM* (simplest) or *Key Vault
   certificate* (needs step 3 of *Before you start*). To make senders present a
   client certificate, change *TLS client authentication* and paste your client
   CA certificate. *Client certificate name* also needs the list of permitted
   names. Port 514 stays open without certificates: see
   [Step 9 of the main README](../README.md#step-9-provide-the-tls-certificate-skip-if-enable_tls--false-or-tls_certificate_source--selfsigned).
5. **Monitoring.** Paste the Log Analytics workspace resource ID (management
   subscription). Leave *Azure Monitor Agent + DCR* on to send syslog to
   Sentinel.
6. **Retention.** Days kept on the VM and in the private Blob archive.
7. **Review + create.** Expect 15-30 minutes. Most of that is Ansible
   configuring the VMs.

If a combination is invalid (for example, an existing resource group with no
name), the deployment stops at validation with one message naming every
problem, before anything is created.

## After the deployment

Open **Subscription > Deployments > (this deployment) > Outputs**:

- `syslogEndpointIp` / `syslogDnsName`: point your log sources here.
- `applicationSecurityGroupId`: give this to the platform team for hub
  firewall and subnet NSG rules.
- `testCommands`: `logger` / `openssl` commands to run from a sender, plus a
  KQL query for Log Analytics.
- `bastionSshCommands`: SSH through Bastion.

To check the collectors without SSH, run these in Cloud Shell:

```bash
git clone https://github.com/mylesagnew/azure-syslog.git && cd azure-syslog
VM_IDS="$(az deployment sub show --name <deployment-name> \
  --query 'properties.outputs.collectorVmIds.value' -o tsv)" scripts/validate.sh
```

Then follow the main README from
[Step 16 (test from a real sender)](../README.md#step-16-test-from-a-real-sender).

## Changes and removal

- **Change settings:** redeploy with the same deployment name and new values
  (**Deployments > (deployment) > Redeploy**). The Ansible step runs again only
  if its inputs changed.
- **Get a newer playbook:** redeploy from the button after the repository's
  `main` branch has been updated.
- Deployments only **add or update**. Turning a feature off or lowering the VM
  count does not delete anything, and there is no "destroy". See
  [bicep/README.md, Cleanup](../bicep/README.md#cleanup): it applies unchanged,
  including the DNS records and Key Vault access left in other subscriptions.

## For maintainers

`azuredeploy.json` is compiled from `bicep/main.bicep`, with the output of
`bicep/scripts/build-bootstrap.sh` (the packaged `ansible/` tree) stored as a
template variable instead of a parameter. After changing anything under `bicep/`,
`ansible/` or `terraform/templates/`:

```bash
arm/build.sh
```

Commit the regenerated `azuredeploy.json` in the same change. The `bicep-arm`
workflow runs `arm/build.sh --check` with a pinned Bicep version (0.49.2) and
fails if the file is stale. Use that version locally too, because other versions
emit slightly different JSON. `build.sh` also checks that every
`createUiDefinition.json` output is a template parameter and that every required
parameter has one. If you add a required parameter, add it to the wizard.

`bicep/main.bicep` must keep compiling to classic ARM JSON (no
`languageVersion`) so the portal can build its parameter form. Avoid typed arrays
(`string[]`) and user-defined types; `build.sh` refuses the output if they
creep in.

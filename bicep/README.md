# Bicep edition (manual deployment)

The same central syslog collector as [`../terraform`](../terraform), written in
Bicep for teams that deploy by hand with `az deployment` instead of running
Terraform. It creates the same resources with the same names, tags (except
`ManagedBy = Bicep`), security settings and Landing Zone wiring, and it runs the
same [`../ansible`](../ansible) playbook on the VMs.

Use **one** edition per deployment. Do not point Terraform and Bicep at the same
resource group.

```
bicep/
  main.bicep                    subscription scope: RG, input checks, cross-subscription wiring, outputs
  main.example.bicepparam       copy to main.bicepparam (git-ignored) and fill in
  modules/collector.bicep       ASG, NSG, PIP, LB, NICs, VMs, log disks, AMA / Entra SSH, DCR, diagnostics, Blob archive
  modules/keyvault-access.bicep Key Vault Secrets User on the TLS secret (or an access policy), in the vault's subscription
  modules/dns-records.bicep     A records in the Private DNS zone, in the connectivity subscription
  modules/ansible-cse.bicep     Custom Script Extension that runs the playbook on each VM
  scripts/build-bootstrap.sh    packages ansible/ into the CSE script (Bicep cannot zip a folder)
  kv-certificate-policy.json    self-issued, auto-renewing PEM certificate policy for `az keyvault certificate create`
```

## How it maps to the Terraform edition

| Terraform | Bicep |
|---|---|
| `terraform.tfvars` (snake_case) | `main.bicepparam` (camelCase, same meaning and defaults) |
| Provider aliases `network`, `dns`, `management` | `networkSubscriptionId`, `dnsSubscriptionId`, `managementSubscriptionId`; modules are scoped to those subscriptions. The deployment itself runs in the workload subscription |
| `terraform_data.input_guards` preconditions | the same checks in `main.bicep` (`guardErrors`): a failed check stops the deployment before anything is created |
| `archive_file` + `templatefile` for the CSE payload | `scripts/build-bootstrap.sh` renders `terraform/templates/bootstrap.sh.tftpl`; Bicep fills in the vars and revision |
| `random_string` suffix on the archive account | `uniqueString(subscription, resource group)`: stable across redeploys |
| `ansible_mode = "bastion_push"` (runs automatically) | deploys infrastructure only; you then run `scripts/ansible-push-via-bastion.sh` yourself (Step 10) |
| `tls_keyvault_generate_certificate = true` | **not available**. Creating a certificate is a Key Vault data-plane call that ARM cannot make. Create it with the CLI first (Step 4) |
| `terraform destroy` | manual cleanup ([Cleanup](#cleanup)) |
| Removing a resource from config deletes it | **does not**. ARM deployments are incremental: lowering `vmCount` or turning off the LB, archive or DNS leaves the old resources in place. Delete them by hand |

`terraform/templates/cloud-init.yaml` and `bootstrap.sh.tftpl` are shared, so
both editions configure the VMs identically.

## Prerequisites

The [main README prerequisites](../README.md#prerequisites) apply unchanged
(permissions, encryption at host, egress, Key Vault certificate, Bastion), with
two differences:

- No Terraform state container, so no *Storage Blob Data Contributor* on one.
- Deploying at subscription scope also needs `Microsoft.Resources/deployments/*`
  on the workload subscription. *Contributor* on the subscription covers it; with
  `createResourceGroup = false` and Contributor on the RG only, ask for a custom
  role with `Microsoft.Resources/deployments/*` at subscription scope.

Tools: Azure CLI with a current Bicep (`az bicep upgrade`; tested with Bicep
0.49.2) and `python3` (for `build-bootstrap.sh`). Azure Cloud Shell has all of them.

## Step-by-step deployment (Azure Cloud Shell)

### Step 1: Get the code and select the workload subscription

```bash
git clone https://github.com/mylesagnew/azure-syslog.git
cd azure-syslog
az account set --subscription "<workload-subscription-id>"
az bicep upgrade
```

### Step 2: Register encryption at host (once per subscription)

```bash
az feature register --namespace Microsoft.Compute --name EncryptionAtHost
az provider register -n Microsoft.Compute
```

Wait until `az feature show --namespace Microsoft.Compute --name EncryptionAtHost --query properties.state` says `Registered`.
Or set `encryptionAtHostEnabled = false`.

### Step 3: Create the admin SSH key

```bash
ssh-keygen -t ed25519 -f ~/.ssh/syslog_admin -C syslog-admin -N ''
export SYSLOG_ADMIN_SSH_PUBLIC_KEY="$(cat ~/.ssh/syslog_admin.pub)"
```

The parameter file reads the key from `SYSLOG_ADMIN_SSH_PUBLIC_KEY`, so export
it again in every new shell.

### Step 4: Provide the TLS certificate (skip if `enableTls = false` or `tlsCertificateSource = 'selfsigned'`)

The certificate must exist **before** you deploy: the template grants the VMs
read access to its secret, and that fails if the secret is missing. The secret's
content type must be `application/x-pem-file`.

To import one from your enterprise CA (recommended), import it as PEM. To have
Key Vault issue a self-signed, auto-renewing one, edit the subject and DNS names
in `bicep/kv-certificate-policy.json` (the endpoint FQDN and every VM name), then:

```bash
az keyvault certificate create \
  --vault-name <key-vault-name> \
  --name syslog-collector-tls \
  --policy @bicep/kv-certificate-policy.json
```

This is a data-plane call: the vault firewall must allow Cloud Shell, or run it
from a machine that can reach the vault's private endpoint.

To make senders present a client certificate, set `tlsAuthMode`,
`tlsClientCaPem` and, for `x509/name`, `tlsPermittedPeers`. The main README
explains the modes in
[Step 9](../README.md#step-9-provide-the-tls-certificate-skip-if-enable_tls--false-or-tls_certificate_source--selfsigned).

### Step 5: Fill in the parameters

```bash
cp bicep/main.example.bicepparam bicep/main.bicepparam
"${EDITOR:-nano}" bicep/main.bicepparam
```

The [main README's Step 6](../README.md#step-6-collect-the-landing-zone-details)
shows how to look up each Landing Zone value. Parameter names are the camelCase
form of the Terraform variable names.

### Step 6: Build the Ansible bootstrap (only for `ansibleMode = 'cse'`)

```bash
bicep/scripts/build-bootstrap.sh
```

It writes `bicep/.build/bootstrap.sh` (git-ignored), which `main.bicepparam`
loads. Re-run it whenever anything under `ansible/` changes. The output is
deterministic, so an unchanged playbook does not re-run the extension.

For `bastion_push` or `none`, comment out the `ansibleBootstrapTemplate` line in
`main.bicepparam`.

### Step 7: Validate and preview

```bash
DEPLOYMENT=azure-syslog-prd
LOCATION=australiaeast

az deployment sub validate --name "$DEPLOYMENT" --location "$LOCATION" \
  --template-file bicep/main.bicep --parameters bicep/main.bicepparam

az deployment sub what-if --name "$DEPLOYMENT" --location "$LOCATION" \
  --template-file bicep/main.bicep --parameters bicep/main.bicepparam
```

A failed input check shows up here as an error naming every problem, for example
`keyVaultId is required when tlsCertificateSource = keyvault.`

Read the what-if output: everything should be **Create** on a first run, and
nothing in the network, DNS, management or Key Vault subscriptions except the
A records and the role assignment or access policy.

### Step 8: Deploy

```bash
az deployment sub create --name "$DEPLOYMENT" --location "$LOCATION" \
  --template-file bicep/main.bicep --parameters bicep/main.bicepparam
```

Expect 15-30 minutes; most of it is the Custom Script Extension running Ansible.
Keep the same `--name` for later redeployments so the outputs stay in one place.

### Step 9: Record the outputs

```bash
az deployment sub show --name "$DEPLOYMENT" --query properties.outputs -o json
```

Key outputs: `syslogEndpointIp`, `syslogDnsName`, `collectorPrivateIps`,
`applicationSecurityGroupId` (give it to the platform team for hub firewall and
subnet NSG rules), `bastionSshCommands` and `testCommands`.

### Step 10: Run Ansible yourself (only for `bastion_push` or `none`)

`bastion_push`, from Cloud Shell through Bastion tunnels:

```bash
out() { az deployment sub show --name "$DEPLOYMENT" --query "properties.outputs.$1.value" -o tsv; }
BASTION_NAME=bas-hub-prd-aue-001 \
BASTION_RESOURCE_GROUP=rg-connectivity-prd-aue-001 \
BASTION_SUBSCRIPTION_ID=<bastion-subscription-id> \
VM_IDS="$(out collectorVmIds | paste -sd, -)" \
ADMIN_USERNAME=azureadmin \
SSH_PRIVATE_KEY="$HOME/.ssh/syslog_admin" \
EXTRA_VARS_JSON="$(az deployment sub show --name "$DEPLOYMENT" --query properties.outputs.ansibleExtraVars.value -o json)" \
scripts/ansible-push-via-bastion.sh
```

`none`: save the vars and run the playbook from your own tooling:

```bash
az deployment sub show --name "$DEPLOYMENT" \
  --query properties.outputs.ansibleExtraVars.value -o json > ansible/terraform-vars.json
```

### Step 11: Validate the collectors

```bash
VM_IDS="$(az deployment sub show --name "$DEPLOYMENT" \
  --query 'properties.outputs.collectorVmIds.value' -o tsv)" scripts/validate.sh
```

Then follow the main README from [Step 16 (test from a real sender)](../README.md#step-16-test-from-a-real-sender)
onwards. Everything there applies to the Bicep edition.

## Day-2 changes

Edit `main.bicepparam` (and re-run `build-bootstrap.sh` if `ansible/` changed),
then repeat Steps 7 and 8. The Ansible extension re-runs only when the playbook
or its inputs change.

Things a redeploy will **not** do, because ARM deployments are incremental:

- remove VMs when you lower `vmCount` (delete `vm-*-NN`, its NIC, disks, DNS
  record and role assignments by hand)
- remove the LB, public IPs, archive, DCR or DNS records when you turn them off

NSG rules are defined inline on the NSG, so those *are* kept exactly in step
with the parameters (for example, turning off TLS removes the 6514 rule).

Changing `customData` (`terraform/templates/cloud-init.yaml`) on an existing VM
is rejected by Azure; it only applies to new VMs.

## Cleanup

There is no state file, so remove things explicitly. First note the collector
identities, which you need to find their Key Vault access afterwards:

```bash
az deployment sub show --name "$DEPLOYMENT" --query properties.outputs.collectorPrincipalIds.value
```

With `createResourceGroup = true`:

```bash
RG="$(az deployment sub show --name "$DEPLOYMENT" --query properties.outputs.resourceGroupName.value -o tsv)"
az group delete --name "$RG"
```

**This deletes the archive storage account and its blobs too.** To keep the
archive, move the storage account to another resource group first, or delete the
other resources individually. A *locked* immutability policy blocks the delete
until the blobs expire.

Then remove what the deployment created outside that resource group:

```bash
# A records in the Private DNS zone (connectivity subscription)
az network private-dns record-set a delete --subscription <dns-sub> \
  -g <dns-zone-rg> -z <zone> -n syslog --yes
az network private-dns record-set a delete --subscription <dns-sub> \
  -g <dns-zone-rg> -z <zone> -n vm-syslog-prd-aue-01 --yes   # one per VM

# Key Vault (rbac): role assignments on the secret for the collector identities
az role assignment list --scope "<key-vault-id>/secrets/syslog-collector-tls" -o table
az role assignment delete --assignee <principal-id> --scope "<key-vault-id>/secrets/syslog-collector-tls"

# Key Vault (access_policy): one entry per collector identity
az keyvault delete-policy --name <key-vault-name> --object-id <principal-id>
```

With `createResourceGroup = false`, delete the collector resources inside the
shared RG one by one (`az resource list -g <rg> --tag Repository=azure-syslog`
lists them; the private endpoint NIC and role assignments are untagged). The
shared RG, VNet, DNS zone, workspace, Key Vault and Bastion are never touched.

The deployment history entry stays in the subscription; remove it with
`az deployment sub delete --name "$DEPLOYMENT"` if you want.

## Keeping the portal edition in step

`../arm/azuredeploy.json` is compiled from this folder. After changing any
`.bicep` file, `ansible/` or `terraform/templates/`, run `arm/build.sh` and
commit the result; CI fails otherwise. See [arm/README.md](../arm/README.md#for-maintainers).

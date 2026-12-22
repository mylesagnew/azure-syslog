# Azure portal (ClickOps) deployment from a new subscription

This guide starts with a new, dedicated Azure subscription. You build the network by hand in the Azure portal, then deploy the collectors with this repository's ARM template.

If you already have a subscription, VNet, subnet and routing, go straight to [arm/README.md](../arm/README.md).

> **Status:** the template is compiled and linted in CI, but the guided wizard has not yet been tried in a live portal. Run through this guide in a non-production subscription first.

The names and IP ranges below are examples for an Australia East production deployment. Replace the IP ranges with ones your network team has allocated.

**Contents**

1. [What you will build](#1-what-you-will-build)
2. [Before you start](#2-before-you-start)
3. [Create the subscription](#3-create-the-subscription)
4. [Register resource providers and encryption at host](#4-register-resource-providers-and-encryption-at-host)
5. [Create the network resource group](#5-create-the-network-resource-group)
6. [Create the virtual network](#6-create-the-virtual-network)
7. [Create the subnet NSG](#7-create-the-subnet-nsg)
8. [Peer with the hub](#8-peer-with-the-hub)
9. [Configure routing](#9-configure-routing)
10. [Configure the hub firewall](#10-configure-the-hub-firewall)
11. [Configure private DNS](#11-configure-private-dns)
12. [Prepare the SSH key and TLS certificate](#12-prepare-the-ssh-key-and-tls-certificate)
13. [Collect the resource IDs](#13-collect-the-resource-ids)
14. [Deploy the collectors](#14-deploy-the-collectors)
15. [Verify the deployment](#15-verify-the-deployment)
16. [Troubleshooting](#16-troubleshooting)
17. [Changes and removal](#17-changes-and-removal)
18. [Final checklist](#18-final-checklist)

---

## 1. What you will build

```mermaid
flowchart LR
  S["Syslog senders<br/>(on-premises and spokes)"] -->|"UDP/TCP 514, TLS 6514"| FW["Hub firewall"]
  B["Azure Bastion (hub)"] -->|"SSH 22"| VMS
  FW --> LB
  subgraph SUB["sub-syslog-prd"]
    subgraph SNET["snet-syslog-prd-aue-001"]
      LB["Internal load balancer<br/>lbi-syslog-prd-aue-001"] --> VMS["Collectors<br/>vm-syslog-prd-aue-01<br/>vm-syslog-prd-aue-02"]
      PE["Blob private endpoint"]
    end
    VMS --> PE --> ST["Log archive<br/>(Blob Storage)"]
  end
  VMS -->|"Azure Monitor Agent, HTTPS through the hub firewall"| LAW["Log Analytics / Sentinel"]
```

| Resource | Name | Created by |
|---|---|---|
| Subscription | `sub-syslog-prd` | You |
| Network resource group | `rg-network-syslog-prd-aue-001` | You |
| Virtual network | `vnet-syslog-prd-aue-001` | You |
| Collector subnet | `snet-syslog-prd-aue-001` | You |
| Subnet NSG | `nsg-snet-syslog-prd-aue-001` | You |
| Route table | `rt-syslog-prd-aue-001` | You |
| Workload resource group | `rg-syslog-prd-aue-001` | ARM template |
| NIC NSG | `nsg-syslog-prd-aue-001` | ARM template |
| Application security group | `asg-syslog-prd-aue-001` | ARM template |
| Collector VMs | `vm-syslog-prd-aue-01`, `vm-syslog-prd-aue-02` | ARM template |
| VM network interfaces | `nic-syslog-prd-aue-01`, `nic-syslog-prd-aue-02` | ARM template |
| Log disks | `disk-syslog-prd-aue-01-logs`, `disk-syslog-prd-aue-02-logs` | ARM template |
| Internal load balancer | `lbi-syslog-prd-aue-001` | ARM template |
| Data collection rule | `dcr-syslog-prd-aue-001` | ARM template |
| Archive storage account | `stsyslogprdaue<4 characters>` | ARM template |
| Archive private endpoint | `pep-<storage account>-blob` | ARM template |

The network lives in its own resource group, so you can remove the collectors without deleting the VNet, subnet, route table or subnet NSG.

## 2. Before you start

### Decisions to make first

| Decision | Why it matters |
|---|---|
| **IP range** | It must not overlap any network that is peered or connected to the hub. |
| **Do you need Info or Debug messages in Sentinel?** | By default only Notice and above are sent. Many firewalls log traffic at Info. |
| **Does any sender use facility `local4`?** | By default `local4` is not sent to Sentinel. |
| **Do senders need a fixed IP address?** | The wizard gives the load balancer a dynamic IP address, which you only know after deployment. |

The last three decide which **Deploy to Azure** button you use in [section 14](#14-deploy-the-collectors).

The Info, Debug and `local4` limits apply only to Sentinel. The collectors still write every message they receive to disk and to the archive.

The template deploys Ubuntu 26.04 LTS, which is on Microsoft's [Azure Monitor Agent supported list](https://learn.microsoft.com/en-us/azure/azure-monitor/agents/azure-monitor-agent-supported-operating-systems) (checked 22 December 2026).

### Permissions

*Contributor* alone is not enough, because the template also creates role assignments.

| Scope | Role | Needed for |
|---|---|---|
| Billing account | Permission to create subscriptions | Section 3 |
| `sub-syslog-prd` | Contributor | Network build and deployment |
| `sub-syslog-prd` | Role Based Access Control Administrator, limited to assigning *Storage Blob Data Contributor* | Lets the collectors write to the archive |
| Hub VNet | Network Contributor | Peering |
| Hub firewall policy and hub route tables | Network Contributor, or a request to the network team | Sections 9 and 10 |
| Syslog private DNS zone | Private DNS Zone Contributor | DNS records and VNet link |
| `privatelink.blob.core.windows.net` zone | Private DNS Zone Contributor | VNet link, and the record if Azure Policy does not create it |
| Log Analytics workspace | Log Analytics Contributor | Data collection rule and diagnostic settings |
| Key Vault | Role Based Access Control Administrator, limited to assigning *Key Vault Secrets User* | Lets the collectors read the TLS certificate |
| Key Vault | Key Vault Certificates Officer | Only if you create the certificate yourself |

If the Key Vault uses access policies, replace its two roles with *Key Vault Contributor* and an access policy that lets you create certificates.

**To avoid role assignment rights on the whole subscription:** ask the platform team to create `rg-syslog-prd-aue-001` first and give you the Role Based Access Control Administrator role on that resource group only. Then choose **Use existing** in the wizard. You still need `Microsoft.Resources/deployments/*` on the subscription, because this is a subscription-level deployment.

[rbac-access-request.md](rbac-access-request.md) is an access request you can adapt. It was written for the Terraform edition, so leave out the Terraform state role.

## 3. Create the subscription

Skip this section if your platform team has already provided the subscription.

1. In the [Azure portal](https://portal.azure.com), search for **Subscriptions** and click **+ Add**.
2. On the **Basics** tab, enter `sub-syslog-prd` as the name. Choose the approved billing account, billing profile, invoice section and plan. The fields depend on your billing agreement.
3. On the **Advanced** tab, choose your Microsoft Entra directory and the approved management group.
4. Click **Review + create**, then **Create**.
5. Record the subscription ID.

## 4. Register resource providers and encryption at host

### Resource providers

1. Open **Subscriptions > sub-syslog-prd > Settings > Resource providers**.
2. Select each provider below and click **Register** if it is not already registered:
   - `Microsoft.Compute`
   - `Microsoft.Network`
   - `Microsoft.Storage`
   - `Microsoft.Insights`
   - `Microsoft.OperationalInsights`
   - `Microsoft.KeyVault`
   - `Microsoft.ManagedIdentity`
   - `Microsoft.Security`
3. Click **Refresh** until they all show **Registered**.

### Encryption at host

The wizard turns this on by default. **VM creation fails if the feature is not registered.**

1. Open **Subscriptions > sub-syslog-prd > Settings > Preview features**.
2. Search for `EncryptionAtHost`, select it and click **Register**.
3. Wait until the state is **Registered**. This can take several minutes.
4. Go back to **Resource providers**, select `Microsoft.Compute` and click **Re-register**.

If you cannot find it in the portal, use Cloud Shell:

```bash
az account set --subscription "<subscription-id>"
az feature register --namespace Microsoft.Compute --name EncryptionAtHost
az feature show --namespace Microsoft.Compute --name EncryptionAtHost --query properties.state -o tsv
```

When the last command returns `Registered`, run:

```bash
az provider register -n Microsoft.Compute
```

## 5. Create the network resource group

1. Search for **Resource groups** and click **+ Create**.
2. On the **Basics** tab, enter:

   | Field | Value |
   |---|---|
   | Subscription | `sub-syslog-prd` |
   | Resource group | `rg-network-syslog-prd-aue-001` |
   | Region | Australia East |

3. On the **Tags** tab, add your organisation's tags:

   | Tag | Example value |
   |---|---|
   | `Environment` | Production |
   | `Workload` | syslog |
   | `Owner` | Cyber Security |
   | `CostCenter` | Your approved cost centre |
   | `DataClassification` | Confidential |

4. Click **Review + create**, then **Create**.

## 6. Create the virtual network

| Network | Example CIDR | Usable IPs |
|---|---|---|
| VNet | `10.240.40.0/24` | - |
| Collector subnet | `10.240.40.0/26` | 59 |

A `/26` has plenty of room for the maximum of five collectors, the load balancer and the archive private endpoint.

1. Search for **Virtual networks** and click **+ Create**.
2. On the **Basics** tab, enter:

   | Field | Value |
   |---|---|
   | Subscription | `sub-syslog-prd` |
   | Resource group | `rg-network-syslog-prd-aue-001` |
   | Virtual network name | `vnet-syslog-prd-aue-001` |
   | Region | Australia East |

3. On the **Security** tab, leave **Azure Bastion** and **Azure Firewall** off, because the hub provides them. Set **DDoS protection** to match your Landing Zone policy.
4. On the **IP addresses** tab, replace the suggested address space with your approved range.
5. Edit the `default` subnet, or add a new one:

   | Field | Value |
   |---|---|
   | Name | `snet-syslog-prd-aue-001` |
   | Starting address | `10.240.40.0` |
   | Size | `/26` |
   | Private subnet | Enabled |
   | NAT gateway | None |
   | Network security group | None (added in section 7) |
   | Route table | None (added in section 9) |
   | Service endpoints | None |
   | Subnet delegation | None |

6. Click **Save** or **Add**, then **Review + create**, then **Create**.

> **Outbound access is required.** A private subnet has no default route to the internet, and an internal load balancer does not provide one. The collectors must reach the Ubuntu mirrors while they deploy, or the deployment fails. Sections 9 and 10 set this up through the hub firewall.

## 7. Create the subnet NSG

The ARM template adds its own NSG to each VM network interface. This one is a second layer on the subnet.

1. Search for **Network security groups** and click **+ Create**.
2. Enter:

   | Field | Value |
   |---|---|
   | Subscription | `sub-syslog-prd` |
   | Resource group | `rg-network-syslog-prd-aue-001` |
   | Name | `nsg-snet-syslog-prd-aue-001` |
   | Region | Australia East |

3. Click **Review + create**, then **Create**, then **Go to resource**.
4. Open **Settings > Inbound security rules** and add each rule below. For every rule, set **Source port ranges** to `*` and **Service** to **Custom**.

   | Priority | Name | Source | Destination | Protocol | Destination port | Action |
   |---|---|---|---|---|---|---|
   | 200 | `Allow-Syslog-UDP` | Approved sender CIDRs | Collector subnet CIDR | UDP | 514 | Allow |
   | 210 | `Allow-Syslog-TCP` | Approved sender CIDRs | Collector subnet CIDR | TCP | 514 | Allow |
   | 220 | `Allow-Syslog-TLS` | Approved sender CIDRs | Collector subnet CIDR | TCP | 6514 | Allow |
   | 300 | `Allow-Bastion-SSH` | AzureBastionSubnet CIDR | Collector subnet CIDR | TCP | 22 | Allow |
   | 310 | `Allow-LB-Health-Probe` | Service tag `AzureLoadBalancer` | Collector subnet CIDR | TCP | 514 | Allow |
   | 4000 | `Deny-All-Inbound` | Any | Any | Any | `*` | Deny |

   Add `Deny-All-Inbound` last. It assumes nothing else uses this subnet.

5. **Only if network policies for private endpoints are enabled on this subnet**, add one more rule so the collectors can reach the archive: priority `320`, name `Allow-Archive-Private-Endpoint`, source and destination both the collector subnet CIDR, TCP, port `443`, Allow.
6. Open **Settings > Subnets**, click **+ Associate**, choose `vnet-syslog-prd-aue-001` and `snet-syslog-prd-aue-001`, and click **OK**.

## 8. Peer with the hub

1. Open `vnet-syslog-prd-aue-001` and go to **Settings > Peerings > + Add**.
2. Fill in both sides:

   | Setting | Remote (hub) VNet | Local (syslog) VNet |
   |---|---|---|
   | Peering link name | `peer-hub-to-syslog` | `peer-syslog-to-hub` |
   | Virtual network | Your hub VNet | - |
   | Allow access to the other VNet | Enabled | Enabled |
   | Allow forwarded traffic | Enabled if the hub design needs it | Enabled, so traffic forwarded by the hub firewall is accepted |
   | Gateway or route server | Allow the syslog VNet to use the hub's gateway, if you use ExpressRoute or VPN | Use the hub's gateway, if you use ExpressRoute or VPN |

   The local gateway option only works if the hub has a gateway and the hub side allows its use.

3. Click **Add**, then check that the peering shows **Connected** on both VNets.

Peering is not transitive. Other spokes reach the collectors only through the hub firewall and the routes in the next section.

## 9. Configure routing

If your Landing Zone creates route tables by policy, use those instead and check they do the same job.

### Traffic leaving the collectors

1. Search for **Route tables** and click **+ Create**.
2. Enter:

   | Field | Value |
   |---|---|
   | Subscription | `sub-syslog-prd` |
   | Resource group | `rg-network-syslog-prd-aue-001` |
   | Region | Australia East |
   | Name | `rt-syslog-prd-aue-001` |
   | Propagate gateway routes | **No** if on-premises traffic must pass through the hub firewall. Otherwise follow your Landing Zone design |

3. Click **Review + create**, then **Create**, then open the route table.
4. Open **Settings > Routes**, click **+ Add**, and enter:

   | Field | Value |
   |---|---|
   | Route name | `route-default-to-firewall` |
   | Destination type | IP Addresses |
   | Destination | `0.0.0.0/0` |
   | Next hop type | Virtual appliance |
   | Next hop address | Hub firewall private IP |

5. Open **Settings > Subnets**, click **+ Associate**, and choose `vnet-syslog-prd-aue-001` and `snet-syslog-prd-aue-001`.

### Traffic arriving at the collectors

If senders must pass through the hub firewall, ask the network team to send traffic for the syslog VNet through it too. **Both directions must use the firewall.** If only one does, the firewall can drop TCP and TLS connections.

| Route table on | Destination | Next hop |
|---|---|---|
| The hub's `GatewaySubnet` (for on-premises senders) | `10.240.40.0/24` | Hub firewall private IP |
| Each sender spoke's subnets | `10.240.40.0/24`, or an existing `0.0.0.0/0` route | Hub firewall private IP |

Do not add a `0.0.0.0/0` route to `GatewaySubnet`.

## 10. Configure the hub firewall

Open **Firewall Policies**, select the hub policy and add these rules to the approved rule collections.

**Network rules**

| Source | Destination | Protocol | Port |
|---|---|---|---|
| Approved sender CIDRs | Collector subnet CIDR | UDP | 514 |
| Approved sender CIDRs | Collector subnet CIDR | TCP | 514, 6514 |
| Collector subnet CIDR | Your DNS servers, if you use custom DNS | UDP, TCP | 53 |
| Collector subnet CIDR | Key Vault private endpoint, if it is reached through the firewall | TCP | 443 |

Use the collector subnet CIDR as the destination because the load balancer's IP address does not exist yet. You can narrow it after the deployment.

**Application rules** (source: collector subnet CIDR)

| Destination | Protocol | Purpose |
|---|---|---|
| `azure.archive.ubuntu.com` | HTTP 80, HTTPS 443 | Ubuntu packages |
| `security.ubuntu.com` | HTTP 80, HTTPS 443 | Ubuntu security updates |
| `global.handler.control.monitor.azure.com` | HTTPS 443 | Azure Monitor Agent |
| `<region>.handler.control.monitor.azure.com` | HTTPS 443 | Azure Monitor Agent. For Australia East, use `australiaeast` |
| `<workspace-id>.ods.opinsights.azure.com` | HTTPS 443 | Log ingestion |
| `<vault-name>.vault.azure.net` | HTTPS 443 | Only if the vault has no private endpoint |

- **Turn off TLS inspection for the Azure Monitor addresses.** The agent does not support it.
- `<workspace-id>` is the **Workspace ID** on the Log Analytics workspace's Overview page.
- If your workspace is in another region, add that region's `handler.control` address as well.
- If you use an Azure Monitor Private Link Scope, follow that design instead of the Azure Monitor rules above.
- The archive needs no rule. The collectors reach it through a private endpoint in their own subnet.

See Microsoft's [Azure Monitor Agent network configuration](https://learn.microsoft.com/en-us/azure/azure-monitor/agents/azure-monitor-agent-network-configuration) for the current list.

## 11. Configure private DNS

The collectors must resolve these zones:

| Zone | Needed for |
|---|---|
| Your syslog zone, for example `internal.contoso.com` | The collectors' own names |
| `privatelink.blob.core.windows.net` | The log archive |
| `privatelink.vaultcore.azure.net` | The TLS certificate, if the Key Vault has a private endpoint |

**If the VNet uses Azure-provided DNS**, link each zone to it:

1. Search for **Private DNS zones** and open the zone.
2. Open **Virtual network links** and click **+ Add**.
3. Enter:

   | Field | Value |
   |---|---|
   | Link name | `link-syslog-prd-aue-001` |
   | Subscription | `sub-syslog-prd` |
   | Virtual network | `vnet-syslog-prd-aue-001` |
   | Enable auto registration | No |

4. Click **Create**, then repeat for the other zones.

**If your Landing Zone uses central DNS servers**, open the VNet's **Settings > DNS servers** and enter their addresses. Those servers must resolve the zones above, so links to this VNet are not enough on their own.

**Senders need DNS too.** Every sender that uses the name `syslog.<your-zone>` must be able to resolve the syslog zone.

## 12. Prepare the SSH key and TLS certificate

### SSH key

1. Search for **SSH keys** and click **+ Create**.
2. Choose a resource group and name, and select **Generate new key pair**.
3. Click **Review + create**, then **Create**, then **Download private key and create resource**. You can only download the private key once, so store it securely.
4. Open the SSH key resource and copy the **public** key for the wizard.

### TLS certificate

The certificate must exist **before** you deploy. The easiest option for a test is *Self-signed on the VM* in the wizard, which needs nothing here. For production, use Key Vault:

1. Open the Key Vault and go to **Objects > Certificates > Generate/Import**. If the vault blocks public access, do this from a machine that can reach its private endpoint.
2. Enter:

   | Field | Value |
   |---|---|
   | Method | **Import** a certificate from your enterprise CA (recommended), or **Generate** |
   | Certificate name | `syslog-collector-tls` |
   | Subject | `CN=syslog.<your-zone>` |
   | DNS names | `syslog.<your-zone>`, `vm-syslog-prd-aue-01`, `vm-syslog-prd-aue-02` |
   | Content type | **PEM** |

   An imported certificate must already have this subject and these DNS names, and must be a PEM file containing the private key and the full chain.

3. Click **Create** and wait until the certificate shows as enabled.

**The content type must be PEM** (`application/x-pem-file`). The collector setup stops if it is PKCS #12.

Senders must trust the CA that issued the certificate. If it is self-signed, they must trust the certificate itself.

## 13. Collect the resource IDs

For most resources, open **Overview > JSON View** and copy the **Resource ID**. For the subnet, open the VNet's **JSON View**, find `snet-syslog-prd-aue-001` and copy its `id`. It looks like this:

```text
/subscriptions/<subscription-id>/resourceGroups/rg-network-syslog-prd-aue-001/providers/Microsoft.Network/virtualNetworks/vnet-syslog-prd-aue-001/subnets/snet-syslog-prd-aue-001
```

- [ ] Collector subnet resource ID
- [ ] Syslog private DNS zone resource ID
- [ ] `privatelink.blob.core.windows.net` zone resource ID, only if Azure Policy does not create private endpoint records
- [ ] Azure Bastion resource ID
- [ ] Key Vault resource ID
- [ ] Log Analytics workspace resource ID
- [ ] AzureBastionSubnet CIDR
- [ ] Approved sender CIDRs
- [ ] SSH public key

## 14. Deploy the collectors

### Choose a button

| Button | Use it when |
|---|---|
| [![Deploy to Azure (guided wizard)](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2Fmylesagnew%2Fazure-syslog%2Fmain%2Farm%2Fazuredeploy.json/createUIDefinitionUri/https%3A%2F%2Fraw.githubusercontent.com%2Fmylesagnew%2Fazure-syslog%2Fmain%2Farm%2FcreateUiDefinition.json)<br/>**Guided wizard** | The defaults suit you |
| [![Deploy to Azure (all parameters)](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2Fmylesagnew%2Fazure-syslog%2Fmain%2Farm%2Fazuredeploy.json)<br/>**All parameters** | You need any setting in the next table |

These settings are only on the **All parameters** form:

| Need | Parameter | Value |
|---|---|---|
| Info messages in Sentinel | `dcrSyslogLogLevels` | `["Info","Notice","Warning","Error","Critical","Alert","Emergency"]` |
| Ordinary (not CEF) `local4` messages in Sentinel | `dcrSyslogFacilities` | The default list with `"local4"` added. Leave `dcrCefFacilities` empty |
| A fixed load balancer IP address | `lbPrivateIpAddress` | An unused address in the collector subnet, for example `10.240.40.10` |

Collecting Info can increase Log Analytics cost a great deal, so estimate the volume first.

The **All parameters** form does not take resource IDs for the network, DNS zone, Bastion or workspace. It asks for each one's name, resource group and subscription ID instead. [main.example.bicepparam](../bicep/main.example.bicepparam) shows example values. The rest of this section describes the wizard.

### Basics

| Field | Value |
|---|---|
| Subscription | `sub-syslog-prd` |
| Region | Australia East |
| Landing Zone name | Your Landing Zone name |
| Environment code | `prd` |
| Region short code | `aue` |
| Workload code | `syslog` |
| Owner tag | Your approved owner |
| CostCenter tag | Your approved cost centre |
| Resource group | **Create new**, or **Use existing** if the platform team created it |

If the portal also asks for its own resource group at the top of the tab, choose any value. The template ignores it.

### Network

| Field | Value |
|---|---|
| Collector subnet resource ID | From section 13 |
| Syslog source ranges | Approved sender CIDRs, separated by commas |
| SSH source ranges | AzureBastionSubnet CIDR |
| Internal load balancer | **Yes** (the default is No) |
| Private DNS zone resource ID | Your syslog zone |
| DNS record name | `syslog` |
| Azure Bastion resource ID | Your Bastion host |
| privatelink.blob DNS zone resource ID | Only if Azure Policy does not create private endpoint records |

### Collectors

| Field | Value |
|---|---|
| Number of collectors | **2** (the default is 1) |
| VM size | `Standard_D2as_v5` |
| Availability | Zones 1, 2, 3 |
| Admin username | `azureadmin` |
| Admin SSH public key | From section 12 |
| Log disk size (GiB) | 64 |
| Encryption at host | Yes (needs section 4) |
| Ubuntu Pro | No, unless you need it. It is billed per VM hour |

### TLS

| Field | Value |
|---|---|
| TLS syslog on 6514 | Yes |
| Certificate source | **Key Vault certificate** (the default is self-signed) |
| Key Vault resource ID | From section 13 |
| Certificate name | `syslog-collector-tls` |
| Vault permission model | Match your vault. Azure RBAC is preferred |
| TLS client authentication | **None (encrypt only)**, unless senders must present a certificate |
| Client CA certificate (PEM) | Only shown for the two client certificate options. The certificate of the CA that issued your senders' certificates. Never paste a private key |
| Permitted client names | Only shown for *Client certificate name*. Names from the senders' certificates, separated by commas |

The client authentication options are:

| Option | Who can send on 6514 |
|---|---|
| None (encrypt only) | Any sender in the approved ranges |
| Valid client certificate | Senders with a certificate issued by your client CA |
| Client certificate name | As above, and the certificate's name is on your list |

> **Port 514 stays open without certificates.** If every sender must present one, remove the two port 514 sender rules from the subnet NSG (section 7) and the hub firewall (section 10). Keep `Allow-LB-Health-Probe`, or the load balancer marks the collectors as down.

### Monitoring

| Field | Value |
|---|---|
| Log Analytics workspace resource ID | Your Sentinel workspace |
| Azure Monitor Agent + DCR | Yes |
| CEF facilities | `local4` if your devices send CEF on it. Otherwise blank |
| Diagnostic settings | Yes |

> **If you leave CEF facilities blank, `local4` messages are not sent to Sentinel at all.** If you have senders using `local4` for ordinary syslog, use the **All parameters** form.

The workspace can be in any region. The template creates the data collection rule in the workspace's region.

### Retention

| Field | Value |
|---|---|
| Blob archive | Yes |
| Days kept on the VM | 7 |
| Days kept in Blob Storage | 30, or your retention requirement |
| Immutable (WORM) archive | No, unless formally required |

### Deploy

1. Click **Review + create** and wait for validation to pass.
2. Click **Create**. Allow 15 to 30 minutes. Most of that is the collectors configuring themselves.

## 15. Verify the deployment

### Check the resources

1. Open **Subscriptions > sub-syslog-prd > Deployments**, select the deployment and open **Outputs**.
2. Record `syslogEndpointIp` and `syslogDnsName`. Senders use these.
3. In `rg-syslog-prd-aue-001`, check that both VMs are running.
4. On each VM, open **Extensions + applications** and check that every extension shows **Provisioning succeeded**.
5. Open the load balancer, go to **Monitoring > Metrics** and choose **Health Probe Status**. It should be 100.
6. In the syslog private DNS zone, check that the `syslog` record points to `syslogEndpointIp`.

### Send test messages

From a Linux host inside an approved sender range:

```bash
logger --server syslog.<your-zone> --port 514 --udp "lz-syslog-test udp"
```

```bash
logger --server syslog.<your-zone> --port 514 --tcp "lz-syslog-test tcp"
```

```bash
openssl s_client -connect syslog.<your-zone>:6514 -brief </dev/null
```

The `openssl` command only checks the TLS connection. It does not send a log message. If you require client certificates, add `-cert <client-cert.pem> -key <client-key.pem>`.

The deployment outputs also include an `nc_udp` test. It sends at Info level, so by default it reaches the collector's disk but **not** Sentinel.

### Check a collector

1. Open a VM, click **Connect > Bastion** and sign in as `azureadmin` with your private key.
2. Run:

   ```bash
   sudo grep -r "lz-syslog-test" /var/log/remote/
   ```

The load balancer sends each connection to one collector, so check both.

### Check Sentinel

Allow 5 to 10 minutes. In the Log Analytics workspace, open **Logs** and run:

```kusto
Syslog
| where TimeGenerated > ago(30m)
| where SyslogMessage has "lz-syslog-test"
| project TimeGenerated, HostName, HostIP, Facility, SeverityLevel, SyslogMessage
```

You should see the UDP and TCP messages. CEF messages go to the `CommonSecurityLog` table instead.

In Sentinel, install the **Syslog** solution from the Content hub, and **Common Event Format** if you use CEF.

Once this works, see [Step 18 of the main README](../README.md#step-18-point-your-log-sources-at-the-collector) for connecting your log sources.

## 16. Troubleshooting

| Problem | Check |
|---|---|
| Validation or VM creation fails with an `EncryptionAtHost` error | The feature is registered, and `Microsoft.Compute` was re-registered afterwards (section 4) |
| Authorization error mentioning `roleAssignments/write` | You have the role assignment permissions in section 2 |
| The `ansible-bootstrap` extension fails | Read `/var/log/syslog-lz-bootstrap.log` on the VM. The usual cause is no outbound access to the Ubuntu mirrors |
| The log shows a Key Vault error | The vault's name resolves and is reachable from the subnet, and the certificate's content type is PEM |
| Senders are rejected on 6514 only | If you require client certificates: the sender's certificate comes from the CA you supplied, and for *Client certificate name*, its name is on the list |
| UDP works but TCP or TLS does not | Both directions go through the firewall (section 9) |
| Nothing reaches the collector | In order: the sender's own rules, the hub firewall, the subnet NSG, the NIC NSG. The NIC NSG and the VM's firewall only allow the ranges you entered in the wizard |
| Messages are on disk but not in Sentinel | The severity is Notice or above, the facility is collected, the Azure Monitor addresses are allowed, and TLS inspection is off for them |
| Load balancer probe is unhealthy | The `AzureLoadBalancer` rule exists in the subnet NSG, and the `ansible-bootstrap` extension succeeded |

The [main README](../README.md#troubleshooting) has more.

## 17. Changes and removal

**To change a setting**, open the deployment and click **Redeploy**. Keep the same deployment name and change only the values you need. Turning a feature off or reducing the number of collectors does not delete anything.

**To remove the collectors**, first read [Cleanup in the Bicep guide](../bicep/README.md#cleanup), which applies to this edition too.

> **Deleting `rg-syslog-prd-aue-001` also deletes the log archive.** To keep the logs, move the storage account to another resource group first.

Deleting the resource group leaves these behind, so remove them separately:

- the `syslog` and `vm-syslog-prd-aue-NN` records in the private DNS zone
- the collectors' access to the Key Vault
- the firewall rules and hub routes

The network resource group is not affected.

## 18. Final checklist

**Before you deploy**

- [ ] Subscription created in the correct management group
- [ ] Deployment and role assignment permissions in place
- [ ] Resource providers registered
- [ ] Encryption at host registered
- [ ] VNet and collector subnet created
- [ ] Subnet NSG configured and associated
- [ ] Hub peering connected on both sides
- [ ] Outbound route through the hub firewall in place
- [ ] Sender routes through the hub firewall in place
- [ ] Firewall rules added, with TLS inspection off for Azure Monitor
- [ ] Private DNS working for the collector VNet and the senders
- [ ] SSH key and PEM certificate ready
- [ ] Info level, `local4` and fixed IP decisions made

**After you deploy**

- [ ] Both collectors running, with all extensions succeeded
- [ ] Load balancer health probe at 100
- [ ] UDP and TCP test messages found on a collector
- [ ] TLS connection on 6514 succeeds
- [ ] Test messages found in Sentinel
- [ ] Rotated logs appear in the archive storage account (allow at least a day)

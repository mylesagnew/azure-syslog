# Azure RBAC Access Request – Azure Syslog Service Deployment

**Purpose:** Deploy a hardened, highly available Azure Syslog Service into the existing Azure Landing Zone.

**Region:** Australia East

**Target subnet:** 10.41.4.0/28 (11 usable addresses; the default design needs 4: two collectors, the internal load balancer frontend and the Blob private endpoint)

**Deployment method:** Terraform and Ansible from Azure Cloud Shell. Optionally, an Azure DevOps pipeline using workload identity federation.

**Source repository:** https://github.com/mylesagnew/azure-syslog

### Prerequisites (platform team)

These need rights above the scopes requested below, so the platform team is asked to do them once before deployment:

1. **Create the syslog service resource group** in Australia East. Terraform then runs with `create_resource_group = false` and does not need rights at subscription scope.
2. **Register the EncryptionAtHost feature** on the workload subscription:
   ```bash
   az feature register --namespace Microsoft.Compute --name EncryptionAtHost
   az provider register -n Microsoft.Compute
   ```
3. **Allow egress** from the syslog subnet through the hub firewall to the Ubuntu mirrors and the Azure Monitor Agent endpoints (or an AMPLS), as listed in the repository README.

### Requested permissions

| Role | Requested scope | Why |
|---|---|---|
| Contributor | Syslog service resource group | Creates the VMs, disks, NSG, ASG, internal load balancer, archive storage account, private endpoint and data collection rule |
| Reader | Existing virtual network | Reads the subnet details (no changes to the VNet) |
| Network Contributor, or a custom role with `Microsoft.Network/virtualNetworks/subnets/join/action` | Syslog subnet | Attaches the collector NICs and the load balancer frontend |
| Network Contributor, or the same subnet-join custom role | Private endpoint subnet, if separate | Attaches the Blob Storage private endpoint |
| Private DNS Zone Contributor | Internal syslog DNS zone | Creates the `syslog` A record and one A record per collector |
| Private DNS Zone Contributor | Blob Storage private DNS zone, only if Azure Policy does not register private endpoints | Links the private endpoint to `privatelink.blob.core.windows.net` |
| Log Analytics Contributor | Existing Log Analytics workspace | Uses the workspace as the destination for the data collection rule and diagnostic settings (this is the role the repository's pipeline uses) |
| Storage Blob Data Contributor | Terraform state container | Reads and writes Terraform state with Entra ID (no storage account keys) |
| Role Based Access Control Administrator, with conditions (see below) | Syslog service resource group | Grants the collectors write access to the log archive and, optionally, Entra ID SSH login |
| Role Based Access Control Administrator, with conditions (see below) | Existing Key Vault | Grants the collectors read access to the TLS certificate secret only |
| Reader | Existing Azure Bastion | Admin SSH access through the Bastion tunnel (only needed for the optional `bastion_push` Ansible mode) |

If the Key Vault uses access policies instead of Azure RBAC, replace its RBAC Administrator row with a role that can write access policies (for example *Key Vault Contributor*). If Terraform is to issue the TLS certificate itself (`tls_keyvault_generate_certificate = true`), *Key Vault Certificates Officer* is also needed on the vault. Both are off by default.

### Access management restrictions

Each RBAC Administrator assignment carries an ABAC condition that limits which roles it can grant or remove:

| Scope | Roles that can be assigned |
|---|---|
| Syslog service resource group | Storage Blob Data Contributor (to the collectors' managed identities, on the archive container); Virtual Machine Administrator Login (to approved Entra ID admin groups, on the collector VMs, only if Entra ID SSH login is enabled) |
| Existing Key Vault | Key Vault Secrets User (to the collectors' managed identities, on the TLS certificate secret only) |

No other roles can be assigned. The repository's `devops/rbac.tf` contains the exact condition.

### Security controls

- Human privileged access is provided through PIM.
- Maximum recommended activation period of four hours.
- MFA and a change reference are required to activate.
- Access is limited to the workload and the shared-service resources listed above.
- No Owner permissions at subscription scope.
- No permanent privileged access for humans.
- If the optional Azure DevOps pipeline is used, its user-assigned managed identity holds the same roles permanently (a pipeline cannot activate PIM). That identity has no secrets: it authenticates through workload identity federation, and deployments go through a protected environment that needs an approval.
- Existing Landing Zone firewall, routing and security policies stay under platform team control. The subnet NSG and UDR are not changed; the deployment adds its own NIC-level NSG.

### Business justification

These permissions are needed to provision, configure and validate the Azure Syslog Service: virtual machines, encrypted storage, internal load balancing, network security controls, private endpoints, DNS integration, managed identities and Microsoft Sentinel log ingestion.

The requested access supports infrastructure-as-code deployment, repeatability, auditability, separation of duties and least privilege.

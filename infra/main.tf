# the azurerm provider talks to the Azure API. it logs in with "az login",
# so no password is stored in this file.
terraform {
  required_version = ">= 1.9"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
  }
}

provider "azurerm" {
  features {}
  subscription_id = var.subscription_id
}

# a separate resource group for this project. "terraform destroy" removes only
# this group, so other resources in the subscription are never touched.
resource "azurerm_resource_group" "main" {
  name     = "who-would-rg"
  location = var.location
}

# a private virtual network and a subnet inside it. the VM gets its private IP
# from the subnet.
resource "azurerm_virtual_network" "main" {
  name                = "who-would-vnet"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  address_space       = ["10.0.0.0/16"]
}

resource "azurerm_subnet" "main" {
  name                 = "who-would-subnet"
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = ["10.0.1.0/24"]
}

# a static public IP, so the address stays the same when the VM restarts.
resource "azurerm_public_ip" "main" {
  name                = "who-would-ip"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  allocation_method   = "Static"
  sku                 = "Standard"
}

# the network security group is the firewall. it has two allow rules: port 80
# for everyone and port 22 only for the admin IPs. everything else, also the
# database port 5432, is denied by default.
resource "azurerm_network_security_group" "main" {
  name                = "who-would-nsg"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name

  security_rule {
    name                       = "allow-http"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "80"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "allow-ssh"
    priority                   = 110
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "22"
    source_address_prefixes    = var.ssh_source_ips
    destination_address_prefix = "*"
  }
}

# this attaches the firewall to the subnet, so it protects the VM.
resource "azurerm_subnet_network_security_group_association" "main" {
  subnet_id                 = azurerm_subnet.main.id
  network_security_group_id = azurerm_network_security_group.main.id
}

# the network interface connects the VM to the subnet and the public IP.
resource "azurerm_network_interface" "main" {
  name                = "who-would-nic"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name

  ip_configuration {
    name                          = "main"
    subnet_id                     = azurerm_subnet.main.id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = azurerm_public_ip.main.id
  }
}

# the VM itself: Ubuntu 24.04, SSH key login only, password login disabled.
# cloud-init installs Docker and Docker Compose on the first boot.
resource "azurerm_linux_virtual_machine" "main" {
  name                            = "who-would-vm"
  location                        = azurerm_resource_group.main.location
  resource_group_name             = azurerm_resource_group.main.name
  size                            = var.vm_size
  admin_username                  = "azureuser"
  disable_password_authentication = true
  network_interface_ids           = [azurerm_network_interface.main.id]
  custom_data                     = base64encode(file("${path.module}/cloud-init.yaml"))

  admin_ssh_key {
    username   = "azureuser"
    public_key = file(pathexpand(var.ssh_public_key_path))
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "StandardSSD_LRS"
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "ubuntu-24_04-lts"
    sku       = "server"
    version   = "latest"
  }
}

# the deploy identity: a managed identity without a password that the
# pipeline logs in as.
resource "azurerm_user_assigned_identity" "deploy" {
  name                = "who-would-deploy"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
}

# the federated credential trusts only GitHub Actions tokens from the main
# branch of this repo (OIDC).
resource "azurerm_federated_identity_credential" "github" {
  name                      = "github-main"
  user_assigned_identity_id = azurerm_user_assigned_identity.deploy.id
  issuer                    = "https://token.actions.githubusercontent.com"
  subject                   = "repo:${var.github_repo}:ref:refs/heads/main"
  audience                  = ["api://AzureADTokenExchange"]
}

# the role assignment lets the deploy identity manage only this one VM.
resource "azurerm_role_assignment" "deploy" {
  scope                = azurerm_linux_virtual_machine.main.id
  role_definition_name = "Virtual Machine Contributor"
  principal_id         = azurerm_user_assigned_identity.deploy.principal_id
}

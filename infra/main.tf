# Four machines in one AWS zone, laid out like the reverse proxy lesson:
#
#   - the proxy (nginx), the only one of our three with a public address
#   - the API server and Postgres, each on its own machine, with private
#     addresses only, so nobody on the internet can reach them
#   - the test runner, which sends the load to our domain like a real user's
#     device would
#
# See infra/README.md.

# A new SSH key for these machines. The private half is saved in
# infra/secrets/, which git ignores.
resource "tls_private_key" "ssh" {
  algorithm = "ED25519"
}

resource "local_sensitive_file" "ssh_key" {
  content         = tls_private_key.ssh.private_key_openssh
  filename        = "${path.module}/secrets/ssh-key.pem"
  file_permission = "0600"
}

resource "aws_key_pair" "this" {
  key_name_prefix = "the-food-app-"
  public_key      = tls_private_key.ssh.public_key_openssh
}

# Only your current IP address can log in with SSH.
data "http" "my_ip" {
  url = "https://ipv4.icanhazip.com"
}

locals {
  my_cidr = "${chomp(data.http.my_ip.response_body)}/32"
}

# The latest Ubuntu 26.04 for ARM, as Canonical publishes it.
data "aws_ssm_parameter" "ubuntu" {
  name = "/aws/service/canonical/ubuntu/server/26.04/stable/current/arm64/hvm/ebs-gp3/ami-id"
}

# --- The private network (VPC) ---

resource "aws_vpc" "this" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_hostnames = true
  tags                 = { Name = "the-food-app" }
}

resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id
}

# The public side: machines here get a public address.
resource "aws_subnet" "public" {
  vpc_id                  = aws_vpc.this.id
  cidr_block              = "10.0.1.0/24"
  availability_zone       = var.availability_zone
  map_public_ip_on_launch = true
  tags                    = { Name = "the-food-app-public" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.this.id
  }
}

resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public.id
}

# The private side: no public addresses, so nothing on the internet can start
# a connection to these machines.
resource "aws_subnet" "private" {
  vpc_id            = aws_vpc.this.id
  cidr_block        = "10.0.2.0/24"
  availability_zone = var.availability_zone
  tags              = { Name = "the-food-app-private" }
}

# The private machines still have to download Docker and our images while we
# set them up. They do it through the proxy machine, which forwards their
# traffic to the internet (see local.proxy_user_data). AWS's own NAT gateway
# does the same job, but it bills by the hour and doesn't delete itself with
# the machines. During a test, the private machines send nothing to the
# internet, so this costs the proxy nothing we measure.
resource "aws_route_table" "private" {
  vpc_id = aws_vpc.this.id
  route {
    cidr_block           = "0.0.0.0/0"
    network_interface_id = aws_instance.proxy.primary_network_interface_id
  }
}

resource "aws_route_table_association" "private" {
  subnet_id      = aws_subnet.private.id
  route_table_id = aws_route_table.private.id
}

# --- Firewalls (security groups) ---

resource "aws_security_group" "proxy" {
  name_prefix = "the-food-app-proxy-"
  vpc_id      = aws_vpc.this.id

  ingress {
    description = "SSH, from your IP only"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [local.my_cidr]
  }
  ingress {
    description = "HTTP: the Lets Encrypt check, and the redirect to HTTPS"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
  ingress {
    description = "HTTPS: the app"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
  ingress {
    description = "Downloads from the private machines, forwarded to the internet"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = [aws_subnet.private.cidr_block]
  }
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_security_group" "api" {
  name_prefix = "the-food-app-api-"
  vpc_id      = aws_vpc.this.id

  ingress {
    description     = "Our API server, from nginx only"
    from_port       = 8080
    to_port         = 8080
    protocol        = "tcp"
    security_groups = [aws_security_group.proxy.id]
  }
  ingress {
    description     = "SSH, through the proxy machine"
    from_port       = 22
    to_port         = 22
    protocol        = "tcp"
    security_groups = [aws_security_group.proxy.id]
  }
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_security_group" "db" {
  name_prefix = "the-food-app-db-"
  vpc_id      = aws_vpc.this.id

  ingress {
    description     = "Postgres, from the API server only"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.api.id]
  }
  ingress {
    description     = "SSH, through the proxy machine"
    from_port       = 22
    to_port         = 22
    protocol        = "tcp"
    security_groups = [aws_security_group.proxy.id]
  }
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_security_group" "runner" {
  name_prefix = "the-food-app-runner-"
  vpc_id      = aws_vpc.this.id

  ingress {
    description = "SSH, from your IP only"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [local.my_cidr]
  }
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# --- The machines ---

locals {
  # The safety net: each machine shuts itself down after lifetime_hours, and
  # because of instance_initiated_shutdown_behavior, AWS then deletes it.
  self_destruct = <<-EOT
    #!/bin/bash
    shutdown -h +${var.lifetime_hours * 60}
  EOT

  # The proxy machine also forwards the private machines' traffic to the
  # internet, and rewrites it to come from its own address (NAT).
  proxy_user_data = <<-EOT
    #!/bin/bash
    shutdown -h +${var.lifetime_hours * 60}
    sysctl -w net.ipv4.ip_forward=1
    IFACE=$(ip -4 route show default | awk '{print $5}')
    if command -v iptables > /dev/null; then
      iptables -t nat -A POSTROUTING -s ${aws_subnet.private.cidr_block} -o "$IFACE" -j MASQUERADE
    else
      nft add table ip nat
      nft add chain ip nat postrouting '{ type nat hook postrouting priority 100 ; }'
      nft add rule ip nat postrouting ip saddr ${aws_subnet.private.cidr_block} oifname "$IFACE" masquerade
    fi
  EOT

  # Fixed private addresses, so the configs are easy to read.
  api_ip = "10.0.2.10"
  db_ip  = "10.0.2.20"
}

resource "aws_instance" "proxy" {
  ami                                  = data.aws_ssm_parameter.ubuntu.insecure_value
  instance_type                        = var.proxy_instance_type
  subnet_id                            = aws_subnet.public.id
  vpc_security_group_ids               = [aws_security_group.proxy.id]
  key_name                             = aws_key_pair.this.key_name
  user_data                            = local.proxy_user_data
  instance_initiated_shutdown_behavior = "terminate"
  # Needed to forward traffic that isn't its own.
  source_dest_check = false

  root_block_device {
    volume_size = var.disk_gb
    volume_type = "gp3"
  }

  tags = { Name = "the-food-app-proxy" }
}

resource "aws_instance" "api" {
  ami                                  = data.aws_ssm_parameter.ubuntu.insecure_value
  instance_type                        = var.api_instance_type
  subnet_id                            = aws_subnet.private.id
  private_ip                           = local.api_ip
  vpc_security_group_ids               = [aws_security_group.api.id]
  key_name                             = aws_key_pair.this.key_name
  user_data                            = local.self_destruct
  instance_initiated_shutdown_behavior = "terminate"

  root_block_device {
    volume_size = var.disk_gb
    volume_type = "gp3"
  }

  tags = { Name = "the-food-app-api" }
}

resource "aws_instance" "db" {
  ami                                  = data.aws_ssm_parameter.ubuntu.insecure_value
  instance_type                        = var.db_instance_type
  subnet_id                            = aws_subnet.private.id
  private_ip                           = local.db_ip
  vpc_security_group_ids               = [aws_security_group.db.id]
  key_name                             = aws_key_pair.this.key_name
  user_data                            = local.self_destruct
  instance_initiated_shutdown_behavior = "terminate"

  root_block_device {
    volume_size = var.disk_gb
    volume_type = "gp3"
  }

  tags = { Name = "the-food-app-db" }
}

resource "aws_instance" "runner" {
  ami                                  = data.aws_ssm_parameter.ubuntu.insecure_value
  instance_type                        = var.runner_instance_type
  subnet_id                            = aws_subnet.public.id
  vpc_security_group_ids               = [aws_security_group.runner.id]
  key_name                             = aws_key_pair.this.key_name
  user_data                            = local.self_destruct
  instance_initiated_shutdown_behavior = "terminate"

  root_block_device {
    volume_size = var.disk_gb
    volume_type = "gp3"
  }

  tags = { Name = "the-food-app-runner" }
}

# An SSH config, so every script can say "ssh api" or "ssh db". The private
# machines are reached through the proxy machine (ProxyJump).
resource "local_file" "ssh_config" {
  filename        = "${path.module}/secrets/ssh_config"
  file_permission = "0600"
  content         = <<-EOT
    Host *
      User ubuntu
      IdentityFile ${abspath(local_sensitive_file.ssh_key.filename)}
      IdentitiesOnly yes
      UserKnownHostsFile ${abspath(path.module)}/secrets/known_hosts
      StrictHostKeyChecking accept-new
      ServerAliveInterval 30
      ConnectTimeout 10

    Host proxy
      HostName ${aws_instance.proxy.public_ip}

    Host runner
      HostName ${aws_instance.runner.public_ip}

    Host api
      HostName ${local.api_ip}
      ProxyJump proxy

    Host db
      HostName ${local.db_ip}
      ProxyJump proxy
  EOT
}

# Point the domain at the proxy machine. It's DNS only (not proxied by
# Cloudflare), so nginx on our proxy is what answers.
data "cloudflare_zone" "this" {
  filter = { name = var.cloudflare_zone }
}

resource "cloudflare_dns_record" "api" {
  zone_id = data.cloudflare_zone.this.zone_id
  name    = var.domain
  type    = "A"
  content = aws_instance.proxy.public_ip
  ttl     = 60
  proxied = false
}

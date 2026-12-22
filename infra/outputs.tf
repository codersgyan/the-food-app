output "proxy_ip" {
  value = aws_instance.proxy.public_ip
}

output "runner_ip" {
  value = aws_instance.runner.public_ip
}

output "api_private_ip" {
  value = aws_instance.api.private_ip
}

output "db_private_ip" {
  value = aws_instance.db.private_ip
}

output "domain" {
  value = var.domain
}

output "ssh_config" {
  value = abspath(local_file.ssh_config.filename)
}

output "region" {
  value = var.region
}

# For up.sh, to restart a machine that boots without our SSH key.
output "instance_ids" {
  value = {
    proxy  = aws_instance.proxy.id
    api    = aws_instance.api.id
    db     = aws_instance.db.id
    runner = aws_instance.runner.id
  }
}

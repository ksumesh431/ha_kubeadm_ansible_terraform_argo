# ------------------------------------------------------------------------------
# Nodes
# ------------------------------------------------------------------------------

data "aws_ssm_parameter" "node_ami" {
  name = var.node_ami_ssm_parameter
}

resource "aws_instance" "node" {
  for_each = local.nodes

  ami                         = data.aws_ssm_parameter.node_ami.value
  instance_type               = each.value.instance_type
  subnet_id                   = aws_subnet.private["${each.value.az_index}-${each.value.role}"].id
  private_ip                  = each.value.private_ip
  associate_public_ip_address = false
  source_dest_check           = true

  vpc_security_group_ids = [aws_security_group.this[local.role_security_group[each.value.role]].id]
  iam_instance_profile   = aws_iam_instance_profile.node.name

  user_data                   = templatefile("${path.module}/templates/cloud-init.yaml.tftpl", { hostname = each.key, role = each.value.role })
  user_data_replace_on_change = true

  # t-family instances are burstable. Standard credits keep behaviour
  # predictable and never silently bill unlimited mode. The block is only
  # rendered for burstable types, where the argument is valid.
  dynamic "credit_specification" {
    for_each = can(regex("^t[234][a-z]?\\.", each.value.instance_type)) ? [1] : []

    content {
      cpu_credits = "standard"
    }
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    instance_metadata_tags      = "disabled"
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = each.value.volume_gb
    encrypted             = true
    delete_on_termination = true

    tags = {
      Name = "${var.name_prefix}-${each.key}-root"
    }
  }

  tags = merge(
    {
      Name                                        = "${var.name_prefix}-${each.key}"
      Role                                        = each.value.role
      "kubernetes.io/cluster/${var.cluster_name}" = "owned"
    },
    local.role_node_labels[each.value.role],
  )
}

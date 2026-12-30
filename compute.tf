# ------------------------------------------------------------------------------
# Cross-variable validation that Terraform cannot express in a variable block
# (validation blocks may only reference the variable being validated).
# ------------------------------------------------------------------------------

resource "terraform_data" "input_validation" {
  input = {
    az_count = var.az_count
    nodes    = var.nodes
  }

  lifecycle {
    precondition {
      condition     = contains([3, 5], length([for n in values(var.nodes) : n if n.role == "etcd"]))
      error_message = "nodes must contain 3 or 5 entries with role = etcd: Step 4 scales the external etcd quorum 3 -> 5 -> 3."
    }

    precondition {
      condition     = length([for n in values(var.nodes) : n if n.role == "control-plane"]) == 3
      error_message = "nodes must contain exactly 3 entries with role = control-plane."
    }

    precondition {
      condition     = contains([1, 2], length([for n in values(var.nodes) : n if n.role == "worker"]))
      error_message = "nodes must contain 1 or 2 entries with role = worker."
    }

    precondition {
      condition     = alltrue([for n in values(var.nodes) : n.az_index >= 0 && n.az_index < var.az_count])
      error_message = "Every node az_index must be >= 0 and < az_count."
    }

    precondition {
      condition = alltrue([
        for n in values(var.nodes) :
        # Subnets are always /24 by construction (vpc_cidr is /16 to /20, and
        # subnet_newbits = 24 - prefix), so comparing network addresses is exact.
        cidrhost(local.private_subnets["${n.az_index}-${n.role}"].cidr, 0) == cidrhost("${n.private_ip}/24", 0)
      ])
      error_message = "Every node private_ip must fall inside the /24 subnet for its role and az_index (az_index * 4 + role index)."
    }
  }
}

# ------------------------------------------------------------------------------
# Nodes
# ------------------------------------------------------------------------------

data "aws_ssm_parameter" "node_ami" {
  name = var.node_ami_ssm_parameter
}

resource "aws_instance" "node" {
  for_each = var.nodes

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
    for_each = can(regex("^t[234]\\.", each.value.instance_type)) ? [1] : []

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

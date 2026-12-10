# ------------------------------------------------------------------------------
# Four security groups:
#   nlb    - attached to the internal NLB only
#   etcd   - the three dedicated etcd nodes
#   cp     - the three control-plane nodes
#   worker - the two standard worker nodes
#
# There is no SSH (22) rule anywhere, and no ingress rule references
# 0.0.0.0/0. Administrative access is SSM Session Manager over the NAT gateway.
# ------------------------------------------------------------------------------

resource "aws_security_group" "this" {
  for_each = {
    nlb    = { name = "${var.name_prefix}-nlb", description = "Internal NLB for the Kubernetes API server" }
    etcd   = { name = "${var.name_prefix}-etcd", description = "External etcd members (peer and client traffic)" }
    cp     = { name = "${var.name_prefix}-cp", description = "Kubernetes control-plane nodes" }
    worker = { name = "${var.name_prefix}-worker", description = "Kubernetes worker nodes" }
  }

  name        = each.value.name
  description = each.value.description
  vpc_id      = aws_vpc.this.id

  tags = {
    Name = each.value.name
  }
}

resource "aws_vpc_security_group_ingress_rule" "from_sg" {
  for_each = local.ingress_sg_rules

  security_group_id            = aws_security_group.this[each.value.target].id
  description                  = "${each.value.protocol}/${each.value.from_port} from ${each.value.source}"
  ip_protocol                  = each.value.protocol
  from_port                    = each.value.from_port
  to_port                      = each.value.to_port
  referenced_security_group_id = aws_security_group.this[each.value.source].id
}

resource "aws_vpc_security_group_ingress_rule" "from_cidr" {
  for_each = local.ingress_cidr_rules

  security_group_id = aws_security_group.this[each.value.target].id
  description       = "${each.value.protocol}/${each.value.from_port}-${each.value.to_port} from the VPC CIDR"
  ip_protocol       = each.value.protocol
  from_port         = each.value.from_port
  to_port           = each.value.to_port
  cidr_ipv4         = each.value.cidr
}

# Nodes need unrestricted egress: apt mirrors, container registries, GitHub and
# the SSM public endpoints (no interface endpoints are created by default).
resource "aws_vpc_security_group_egress_rule" "node_all" {
  for_each = toset(["etcd", "cp", "worker"])

  security_group_id = aws_security_group.this[each.value].id
  description       = "All outbound traffic (packages, images, GitHub, SSM)"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

# The NLB forwards to the control planes on 6443 and nothing else. Note that NLB
# instance targets preserve the client IP, so the control-plane SG must also
# allow the client roles directly (rules above).
resource "aws_vpc_security_group_egress_rule" "nlb_to_cp" {
  security_group_id            = aws_security_group.this["nlb"].id
  description                  = "Forward API traffic to control-plane nodes"
  ip_protocol                  = "tcp"
  from_port                    = 6443
  to_port                      = 6443
  referenced_security_group_id = aws_security_group.this["cp"].id
}

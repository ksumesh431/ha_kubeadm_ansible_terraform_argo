# ------------------------------------------------------------------------------
# Internal NLB in front of the three control planes, TCP passthrough on 6443.
#
# Step 2 passes this DNS name to kubeadm as the control-plane endpoint. After
# Step 1 the targets are registered but unhealthy: nothing listens on 6443 until
# kube-apiserver exists. That is expected and Step 2's gate requires all three
# healthy.
# ------------------------------------------------------------------------------

resource "aws_lb" "this" {
  name               = "${var.name_prefix}-api"
  internal           = true
  load_balancer_type = "network"

  # Spread the NLB across the control-plane subnets, one per AZ.
  subnets = [
    for key, subnet in local.private_subnets :
    aws_subnet.private[key].id if subnet.role == "control-plane"
  ]

  security_groups = [aws_security_group.this["nlb"].id]

  # NLB defaults this to false, which would pin API traffic to a single AZ.
  enable_cross_zone_load_balancing = true
  enable_deletion_protection       = false

  tags = {
    Name = "${var.name_prefix}-api"
  }
}

resource "aws_lb_target_group" "api" {
  name        = "${var.name_prefix}-api-6443"
  port        = 6443
  protocol    = "TCP"
  target_type = "instance"
  vpc_id      = aws_vpc.this.id

  deregistration_delay = 30

  health_check {
    protocol            = "TCP"
    port                = "traffic-port"
    interval            = 10
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }

  tags = {
    Name = "${var.name_prefix}-api-6443"
  }
}

resource "aws_lb_listener" "api" {
  load_balancer_arn = aws_lb.this.arn
  port              = 6443
  protocol          = "TCP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.api.arn
  }
}

resource "aws_lb_target_group_attachment" "control_plane" {
  for_each = local.control_plane_nodes

  target_group_arn = aws_lb_target_group.api.arn
  target_id        = aws_instance.node[each.key].id
  port             = 6443
}

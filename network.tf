data "aws_availability_zones" "available" {
  state = "available"
}

# ------------------------------------------------------------------------------
# VPC and subnets
#
# Native resources rather than terraform-aws-modules/vpc: one subnet per node
# role per AZ needs an exact AZ mapping that the module cannot express without
# index games. for_each keys make the layout explicit and stable.
# ------------------------------------------------------------------------------

resource "aws_vpc" "this" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = var.vpc_name
  }
}

resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id

  tags = {
    Name = "${var.vpc_name}-igw"
  }
}

resource "aws_subnet" "private" {
  for_each = local.private_subnets

  vpc_id                  = aws_vpc.this.id
  cidr_block              = each.value.cidr
  availability_zone       = data.aws_availability_zones.available.names[each.value.az_index]
  map_public_ip_on_launch = false

  tags = {
    Name                                        = "${var.name_prefix}-${each.key}"
    Role                                        = each.value.role
    "kubernetes.io/role/internal-elb"           = "1"
    "kubernetes.io/cluster/${var.cluster_name}" = "shared"
  }
}

resource "aws_subnet" "public" {
  for_each = local.public_subnets

  vpc_id                  = aws_vpc.this.id
  cidr_block              = each.value.cidr
  availability_zone       = data.aws_availability_zones.available.names[each.value.az_index]
  map_public_ip_on_launch = false

  tags = {
    Name                                        = "${var.name_prefix}-${each.key}"
    Role                                        = "public"
    "kubernetes.io/role/elb"                    = "1"
    "kubernetes.io/cluster/${var.cluster_name}" = "shared"
  }
}

# ------------------------------------------------------------------------------
# Routing
# ------------------------------------------------------------------------------

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id

  tags = {
    Name = "${var.vpc_name}-public"
  }
}

resource "aws_route" "public_internet" {
  route_table_id         = aws_route_table.public.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.this.id
}

resource "aws_route_table_association" "public" {
  for_each = local.public_subnets

  subnet_id      = aws_subnet.public[each.key].id
  route_table_id = aws_route_table.public.id
}

resource "aws_eip" "nat" {
  for_each = local.nat_keys

  domain = "vpc"

  tags = {
    Name = "${var.vpc_name}-nat-${each.key}"
  }
}

resource "aws_nat_gateway" "this" {
  for_each = local.nat_keys

  allocation_id = aws_eip.nat[each.key].id
  subnet_id     = aws_subnet.public["public-${each.key}"].id

  tags = {
    Name = "${var.vpc_name}-nat-${each.key}"
  }

  depends_on = [aws_internet_gateway.this]
}

resource "aws_route_table" "private" {
  for_each = local.private_route_table_keys

  vpc_id = aws_vpc.this.id

  tags = {
    Name = "${var.vpc_name}-private-${each.key}"
  }
}

resource "aws_route" "private_nat" {
  for_each = local.private_route_table_keys

  route_table_id         = aws_route_table.private[each.key].id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = aws_nat_gateway.this[var.single_nat_gateway ? "0" : each.key].id
}

resource "aws_route_table_association" "private" {
  for_each = local.private_subnets

  subnet_id      = aws_subnet.private[each.key].id
  route_table_id = aws_route_table.private[var.single_nat_gateway ? "shared" : tostring(each.value.az_index)].id
}

# ------------------------------------------------------------------------------
# VPC endpoints
#
# The S3 gateway endpoint is free and keeps AMI/package/S3 traffic off the NAT.
# SSM interface endpoints are optional: the NAT already provides a working path
# to the SSM public endpoints, so they are only needed if egress is restricted.
# ------------------------------------------------------------------------------

resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.this.id
  service_name      = "com.amazonaws.${var.aws_region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [for rt in aws_route_table.private : rt.id]

  tags = {
    Name = "${var.vpc_name}-s3-gateway"
  }
}

resource "aws_security_group" "vpc_endpoints" {
  for_each = local.ssm_endpoint_resources

  name        = "${var.name_prefix}-vpc-endpoints"
  description = "HTTPS from inside the VPC to the SSM interface endpoints"
  vpc_id      = aws_vpc.this.id

  tags = {
    Name = "${var.name_prefix}-vpc-endpoints"
  }
}

resource "aws_vpc_security_group_ingress_rule" "vpc_endpoints_https" {
  for_each = local.ssm_endpoint_resources

  security_group_id = aws_security_group.vpc_endpoints[each.key].id
  description       = "HTTPS from the VPC CIDR"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = var.vpc_cidr
}

resource "aws_vpc_security_group_egress_rule" "vpc_endpoints_all" {
  for_each = local.ssm_endpoint_resources

  security_group_id = aws_security_group.vpc_endpoints[each.key].id
  description       = "Responses back to the VPC"
  ip_protocol       = "-1"
  cidr_ipv4         = var.vpc_cidr
}

resource "aws_vpc_endpoint" "ssm" {
  for_each = local.ssm_endpoint_services

  vpc_id              = aws_vpc.this.id
  service_name        = "com.amazonaws.${var.aws_region}.${each.value}"
  vpc_endpoint_type   = "Interface"
  private_dns_enabled = true
  subnet_ids = [
    for key, subnet in local.private_subnets :
    aws_subnet.private[key].id if subnet.role == "control-plane"
  ]
  security_group_ids = [aws_security_group.vpc_endpoints["this"].id]

  tags = {
    Name = "${var.vpc_name}-${each.value}"
  }
}

# ------------------------------------------------------------------------------
# VPC flow logs (off by default; the lab accepts the reduced visibility)
# ------------------------------------------------------------------------------

resource "aws_cloudwatch_log_group" "flow_log" {
  for_each = local.flow_log_resources

  name              = "/aws/vpc/${var.vpc_name}-flowlogs"
  retention_in_days = 7

  tags = {
    Name = "${var.vpc_name}-flowlogs"
  }
}

resource "aws_iam_role" "flow_log" {
  for_each = local.flow_log_resources

  name = "${var.name_prefix}-vpc-flow-log"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "vpc-flow-logs.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy" "flow_log" {
  for_each = local.flow_log_resources

  name = "${var.name_prefix}-vpc-flow-log"
  role = aws_iam_role.flow_log[each.key].id

  # The ":*" suffix is required: CloudWatch log stream ARNs are not known until
  # the stream is created, so the policy cannot name them individually.
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogGroups", "logs:DescribeLogStreams"]
      Resource = "${aws_cloudwatch_log_group.flow_log[each.key].arn}:*"
    }]
  })
}

resource "aws_flow_log" "this" {
  for_each = local.flow_log_resources

  vpc_id                   = aws_vpc.this.id
  traffic_type             = "ALL"
  log_destination_type     = "cloud-watch-logs"
  log_destination          = aws_cloudwatch_log_group.flow_log[each.key].arn
  iam_role_arn             = aws_iam_role.flow_log[each.key].arn
  max_aggregation_interval = 60

  tags = {
    Name = "${var.vpc_name}-flowlogs"
  }
}

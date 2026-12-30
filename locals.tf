locals {
  # Every taggable resource inherits these through the provider default_tags.
  default_tags = var.tags

  # /24 subnets carved out of vpc_cidr (which is /16 to /20 inclusive).
  subnet_newbits = 24 - tonumber(split("/", var.vpc_cidr)[1])

  # Role index drives the subnet numbering: az_index * 4 + role_index.
  # Private subnets therefore occupy netnums 0-10 and public subnets 12-14.
  role_index = {
    etcd          = 0
    control-plane = 1
    worker        = 2
  }

  # Nine private /24s: one per role per AZ. Deterministic subnet and IP layout
  # means Step 2 can generate etcd certificates and kubeadm joins at plan time.
  private_subnets = {
    for pair in setproduct(range(var.az_count), keys(local.role_index)) :
    "${pair[0]}-${pair[1]}" => {
      az_index = pair[0]
      role     = pair[1]
      cidr     = cidrsubnet(var.vpc_cidr, local.subnet_newbits, pair[0] * 4 + local.role_index[pair[1]])
    }
  }

  # Public /24s host the NAT gateway (and nothing else today).
  public_subnets = {
    for i in range(var.az_count) :
    "public-${i}" => {
      az_index = i
      cidr     = cidrsubnet(var.vpc_cidr, local.subnet_newbits, 12 + i)
    }
  }

  # One NAT gateway when single_nat_gateway is true, otherwise one per AZ.
  nat_keys = var.single_nat_gateway ? { "0" = 0 } : { for i in range(var.az_count) : tostring(i) => i }

  # Route tables follow the NAT shape: one shared table, or one per AZ.
  private_route_table_keys = var.single_nat_gateway ? { "shared" = 0 } : { for i in range(var.az_count) : tostring(i) => i }

  # Node role -> security group key.
  role_security_group = {
    etcd          = "etcd"
    control-plane = "cp"
    worker        = "worker"
  }

  # kubeadm-style role labels carried as EC2 tags so Step 2 can discover them.
  role_node_labels = {
    etcd          = {}
    control-plane = { "node-role.kubernetes.io/control-plane" = "true" }
    worker        = { "node-role.kubernetes.io/worker" = "true" }
  }

  # ---------------------------------------------------------------------------
  # Node plan, derived from counts.
  #
  # Node i (1-based) of a role sits in AZ (i-1) % az_count and gets the static
  # private IP <role subnet>.10 + floor((i-1)/az_count). Names: etcd-N, cp-N,
  # worker-N. Keys are stable for for_each, so scaling etcd_count 3 -> 5 adds
  # etcd-4 and etcd-5 without touching the existing nodes.
  # ---------------------------------------------------------------------------
  role_specs = {
    etcd = {
      prefix        = "etcd"
      role          = "etcd"
      count         = var.etcd_count
      instance_type = var.etcd_instance_type
      volume_gb     = var.etcd_volume_gb
    }
    cp = {
      prefix        = "cp"
      role          = "control-plane"
      count         = var.control_plane_count
      instance_type = var.control_plane_instance_type
      volume_gb     = var.control_plane_volume_gb
    }
    worker = {
      prefix        = "worker"
      role          = "worker"
      count         = var.worker_count
      instance_type = var.worker_instance_type
      volume_gb     = var.worker_volume_gb
    }
  }

  nodes = merge([
    for key, spec in local.role_specs : {
      for i in range(spec.count) :
      "${spec.prefix}-${i + 1}" => {
        role          = spec.role
        az_index      = i % var.az_count
        private_ip    = cidrhost(local.private_subnets["${i % var.az_count}-${spec.role}"].cidr, 10 + floor(i / var.az_count))
        instance_type = spec.instance_type
        volume_gb     = spec.volume_gb
      }
    }
  ]...)

  # Control-plane nodes are the NLB targets.
  control_plane_nodes = { for k, n in local.nodes : k => n if n.role == "control-plane" }

  # ---------------------------------------------------------------------------
  # Security group rules
  #
  # No rule references 0.0.0.0/0: admin access is SSM only and there is no SSH
  # listener at all. Cross-role rules reference security groups, not CIDRs.
  #
  # Cilium datapath is VXLAN tunnel mode, hence UDP/8472 (VXLAN) and TCP/4240
  # (Cilium health). Native routing or ENI mode in Step 2 would change this.
  # ---------------------------------------------------------------------------

  ingress_sg_rules = {
    nlb_6443_from_cp     = { target = "nlb", protocol = "tcp", from_port = 6443, to_port = 6443, source = "cp" }
    nlb_6443_from_worker = { target = "nlb", protocol = "tcp", from_port = 6443, to_port = 6443, source = "worker" }

    etcd_2379_from_etcd = { target = "etcd", protocol = "tcp", from_port = 2379, to_port = 2379, source = "etcd" }
    etcd_2379_from_cp   = { target = "etcd", protocol = "tcp", from_port = 2379, to_port = 2379, source = "cp" }
    etcd_2380_from_etcd = { target = "etcd", protocol = "tcp", from_port = 2380, to_port = 2380, source = "etcd" }

    cp_6443_from_nlb    = { target = "cp", protocol = "tcp", from_port = 6443, to_port = 6443, source = "nlb" }
    cp_6443_from_cp     = { target = "cp", protocol = "tcp", from_port = 6443, to_port = 6443, source = "cp" }
    cp_6443_from_worker = { target = "cp", protocol = "tcp", from_port = 6443, to_port = 6443, source = "worker" }

    cp_10250_from_cp     = { target = "cp", protocol = "tcp", from_port = 10250, to_port = 10250, source = "cp" }
    cp_10250_from_worker = { target = "cp", protocol = "tcp", from_port = 10250, to_port = 10250, source = "worker" }

    cp_8472_from_cp     = { target = "cp", protocol = "udp", from_port = 8472, to_port = 8472, source = "cp" }
    cp_8472_from_worker = { target = "cp", protocol = "udp", from_port = 8472, to_port = 8472, source = "worker" }

    cp_4240_from_cp     = { target = "cp", protocol = "tcp", from_port = 4240, to_port = 4240, source = "cp" }
    cp_4240_from_worker = { target = "cp", protocol = "tcp", from_port = 4240, to_port = 4240, source = "worker" }

    cp_icmp_from_cp     = { target = "cp", protocol = "icmp", from_port = -1, to_port = -1, source = "cp" }
    cp_icmp_from_worker = { target = "cp", protocol = "icmp", from_port = -1, to_port = -1, source = "worker" }

    worker_10250_from_cp     = { target = "worker", protocol = "tcp", from_port = 10250, to_port = 10250, source = "cp" }
    worker_10250_from_worker = { target = "worker", protocol = "tcp", from_port = 10250, to_port = 10250, source = "worker" }

    worker_8472_from_cp     = { target = "worker", protocol = "udp", from_port = 8472, to_port = 8472, source = "cp" }
    worker_8472_from_worker = { target = "worker", protocol = "udp", from_port = 8472, to_port = 8472, source = "worker" }

    worker_4240_from_cp     = { target = "worker", protocol = "tcp", from_port = 4240, to_port = 4240, source = "cp" }
    worker_4240_from_worker = { target = "worker", protocol = "tcp", from_port = 4240, to_port = 4240, source = "worker" }

    worker_icmp_from_cp     = { target = "worker", protocol = "icmp", from_port = -1, to_port = -1, source = "cp" }
    worker_icmp_from_worker = { target = "worker", protocol = "icmp", from_port = -1, to_port = -1, source = "worker" }
  }

  # NodePort range is reachable from inside the VPC only, for the future
  # NodePort/Argo CD path. It never accepts traffic from the internet.
  ingress_cidr_rules = {
    cp_nodeports_from_vpc     = { target = "cp", protocol = "tcp", from_port = 30000, to_port = 32767, cidr = var.vpc_cidr }
    worker_nodeports_from_vpc = { target = "worker", protocol = "tcp", from_port = 30000, to_port = 32767, cidr = var.vpc_cidr }
  }

  # ---------------------------------------------------------------------------
  # Optional resources, keyed so that for_each yields zero instances when off.
  # ---------------------------------------------------------------------------

  flow_log_resources = var.enable_flow_log ? { this = true } : {}

  ssm_endpoint_resources = var.enable_ssm_vpc_endpoints ? { this = true } : {}

  ssm_endpoint_services = var.enable_ssm_vpc_endpoints ? toset(["ssm", "ssmmessages", "ec2messages"]) : toset([])

  # ---------------------------------------------------------------------------
  # prevent_destroy is deliberately absent from every resource in this stack.
  # Nothing here is stateful: the VPC, subnets, NAT, NLB and instances are all
  # reproducible, and Step 4 must terminate an etcd node on purpose to test
  # quorum. Adding the block would make that fault injection impossible.
  # ---------------------------------------------------------------------------
}

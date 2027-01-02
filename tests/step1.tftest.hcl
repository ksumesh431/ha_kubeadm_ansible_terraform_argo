# Step 1 plan-time assertions. `terraform test` runs these against a real plan
# (data sources are read from AWS), but creates nothing.
#
# Variables come from poc_2.auto.tfvars, which Terraform loads for test runs.

run "step1_plan_contract" {
  command = plan

  # --- nodes ---------------------------------------------------------------
  assert {
    condition     = length(aws_instance.node) == var.etcd_count + var.control_plane_count + var.worker_count
    error_message = "The plan must contain etcd_count + control_plane_count + worker_count nodes."
  }

  assert {
    condition     = contains([3, 5], var.etcd_count) && length([for k in keys(aws_instance.node) : k if startswith(k, "etcd-")]) == var.etcd_count
    error_message = "There must be 3 or 5 etcd nodes (matching etcd_count)."
  }

  assert {
    condition     = contains([1, 3], var.control_plane_count) && length([for k in keys(aws_instance.node) : k if startswith(k, "cp-")]) == var.control_plane_count
    error_message = "control_plane_count must be 1 or 3 and the plan must contain that many cp-* nodes."
  }

  assert {
    condition     = contains([1, 2], var.worker_count) && length([for k in keys(aws_instance.node) : k if startswith(k, "worker-")]) == var.worker_count
    error_message = "worker_count must be 1 or 2 and the plan must contain that many worker-* nodes."
  }

  assert {
    condition     = alltrue([for i in aws_instance.node : i.associate_public_ip_address == false])
    error_message = "No node may have a public IP address."
  }

  assert {
    condition     = alltrue([for i in aws_instance.node : i.source_dest_check == true])
    error_message = "source_dest_check must stay true for the VXLAN Cilium datapath."
  }

  assert {
    condition     = alltrue([for i in aws_instance.node : i.metadata_options[0].http_tokens == "required"])
    error_message = "IMDSv2 must be enforced on every node."
  }

  assert {
    condition     = alltrue([for i in aws_instance.node : i.root_block_device[0].encrypted == true])
    error_message = "Every node root volume must be encrypted (account default encryption is off)."
  }

  assert {
    condition = alltrue([
      for k, i in aws_instance.node :
      i.instance_type == (startswith(k, "etcd-") ? var.etcd_instance_type : (startswith(k, "cp-") ? var.control_plane_instance_type : var.worker_instance_type))
    ])
    error_message = "Each node must use its role-specific instance type variable."
  }

  assert {
    condition     = alltrue([for i in aws_instance.node : i.credit_specification[0].cpu_credits == "standard"])
    error_message = "Burstable (t2/t3/t3a/t4g) nodes must use standard CPU credits."
  }

  assert {
    condition     = aws_instance.node["cp-1"].private_ip == "10.30.1.10"
    error_message = "cp-1 must use its planned static private IP."
  }

  assert {
    condition     = aws_instance.node["etcd-3"].private_ip == "10.30.8.10"
    error_message = "etcd-3 must use its planned static private IP."
  }

  # --- network -------------------------------------------------------------
  assert {
    condition     = length(aws_subnet.private) == 9
    error_message = "Expected 9 private subnets (3 roles x 3 AZs)."
  }

  assert {
    condition     = length(aws_subnet.public) == 3
    error_message = "Expected 3 public subnets."
  }

  assert {
    condition     = length(aws_nat_gateway.this) == 1
    error_message = "single_nat_gateway = true must produce exactly one NAT gateway."
  }

  assert {
    condition     = alltrue([for s in aws_subnet.private : s.map_public_ip_on_launch == false])
    error_message = "Private subnets must not auto-assign public IPs."
  }

  assert {
    condition     = length(aws_vpc_endpoint.ssm) == 0
    error_message = "SSM interface endpoints must be absent while enable_ssm_vpc_endpoints = false."
  }

  assert {
    condition     = length(aws_flow_log.this) == 0
    error_message = "Flow logs must be absent while enable_flow_log = false."
  }

  # --- NLB -----------------------------------------------------------------
  assert {
    condition     = aws_lb.this.internal == true
    error_message = "The API NLB must be internal, never internet-facing."
  }

  assert {
    condition     = aws_lb.this.enable_cross_zone_load_balancing == true
    error_message = "Cross-zone load balancing must be enabled so every control plane is used."
  }

  assert {
    condition     = aws_lb_target_group.api.port == 6443 && aws_lb_target_group.api.protocol == "TCP"
    error_message = "The target group must be TCP 6443."
  }

  assert {
    condition     = length(aws_lb_target_group_attachment.control_plane) == var.control_plane_count
    error_message = "Every control-plane node must be registered as an NLB target."
  }

  # --- security groups -----------------------------------------------------
  assert {
    condition     = alltrue([for r in aws_vpc_security_group_ingress_rule.from_cidr : r.cidr_ipv4 != "0.0.0.0/0"])
    error_message = "No CIDR ingress rule may allow 0.0.0.0/0."
  }

  assert {
    condition = alltrue([
      for r in aws_vpc_security_group_ingress_rule.from_sg :
      r.from_port != 22 && r.to_port != 22
    ])
    error_message = "There must be no SSH (22) ingress rule; access is SSM only."
  }

  assert {
    condition     = aws_vpc_security_group_ingress_rule.from_sg["cp_8472_from_worker"].from_port == 8472
    error_message = "Cilium VXLAN (UDP 8472) from workers to control planes must be allowed."
  }

  assert {
    condition     = aws_vpc_security_group_ingress_rule.from_sg["etcd_2380_from_etcd"].from_port == 2380
    error_message = "etcd peer traffic (2380) between etcd members must be allowed."
  }

  assert {
    condition     = length(aws_security_group.this) == 4
    error_message = "Expected exactly four security groups: nlb, etcd, cp, worker."
  }
}

output "aws_region" {
  description = "Region the stack is deployed in."
  value       = var.aws_region
}

output "cluster_name" {
  description = "Kubernetes cluster name used in the ownership tags."
  value       = var.cluster_name
}

output "kubernetes_version" {
  description = "Kubernetes minor version Step 2 targets."
  value       = var.kubernetes_version
}

output "vpc_id" {
  description = "VPC id."
  value       = aws_vpc.this.id
}

output "vpc_cidr" {
  description = "VPC CIDR block."
  value       = aws_vpc.this.cidr_block
}

output "private_subnet_ids" {
  description = "Private subnet ids, keyed az_index-role."
  value       = { for k, s in aws_subnet.private : k => s.id }
}

output "public_subnet_ids" {
  description = "Public subnet ids, keyed public-az_index."
  value       = { for k, s in aws_subnet.public : k => s.id }
}

output "security_group_ids" {
  description = "Security group ids keyed nlb, etcd, cp, worker."
  value       = { for k, s in aws_security_group.this : k => s.id }
}

output "nlb_arn" {
  description = "Internal NLB ARN."
  value       = aws_lb.this.arn
}

output "nlb_dns_name" {
  description = "Internal NLB DNS name. Step 2 passes this to kubeadm as the control-plane endpoint."
  value       = aws_lb.this.dns_name
}

output "target_group_arn" {
  description = "API server target group ARN (targets are unhealthy until Step 2)."
  value       = aws_lb_target_group.api.arn
}

output "kubernetes_api_endpoint" {
  description = "Control-plane endpoint in URL form, derived from the NLB DNS name."
  value       = "https://${aws_lb.this.dns_name}:6443"
}

output "etcd_endpoints" {
  description = "etcd client URLs for the three external members. Step 2 uses these in the kubeadm ExternalEtcd configuration."
  value = [
    for k, n in local.nodes : "https://${n.private_ip}:2379" if n.role == "etcd"
  ]
}

output "nodes" {
  description = "Every node keyed by hostname, with role, private IP, instance id and subnet id."
  value = {
    for k, n in local.nodes : k => {
      role        = n.role
      private_ip  = n.private_ip
      instance_id = aws_instance.node[k].id
      subnet_id   = aws_subnet.private["${n.az_index}-${n.role}"].id
    }
  }
}

output "control_plane_private_ips" {
  description = "Private IPs of the three control-plane nodes, in map order."
  value       = [for k, n in local.nodes : n.private_ip if n.role == "control-plane"]
}

output "etcd_private_ips" {
  description = "Private IPs of the three etcd nodes, in map order."
  value       = [for k, n in local.nodes : n.private_ip if n.role == "etcd"]
}

output "worker_private_ips" {
  description = "Private IPs of the two worker nodes, in map order."
  value       = [for k, n in local.nodes : n.private_ip if n.role == "worker"]
}

output "ansible_transfer_bucket" {
  description = "S3 bucket used by the amazon.aws.aws_ssm connection plugin for file transfer."
  value       = aws_s3_bucket.ansible_transfer.bucket
}

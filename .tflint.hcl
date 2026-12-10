config {
  call_module_type = "all"
}

# Rules shipped with TFLint's bundled terraform ruleset (no plugin download needed).
rule "terraform_required_version" {
  enabled = true
}

rule "terraform_required_providers" {
  enabled = true
}

rule "terraform_unused_declarations" {
  enabled = true
}

rule "terraform_unused_required_providers" {
  enabled = true
}

rule "terraform_deprecated_interpolation" {
  enabled = true
}

# TERRAFORM.md section 2: modules must be pinned to an exact version or immutable ref.
rule "terraform_module_pinned_source" {
  enabled = true
}

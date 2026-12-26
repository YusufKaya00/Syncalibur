# don't {
variable "m" { default = { k = "(" } }
output "x" {
  value = "${lookup(var.m, "k", "(")} and it's %{ if true }yes%{ endif }"
}
locals { doc = <<-EOT
  don't stop {
  EOT
  n = 1 // it's (
}

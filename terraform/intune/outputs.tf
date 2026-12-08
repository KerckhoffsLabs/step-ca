output "profile_ids" {
  description = "The Intune configuration profiles."
  value = {
    trusted_root         = msgraph_resource.trusted_root.id
    trusted_intermediate = msgraph_resource.trusted_intermediate.id
    scep                 = msgraph_resource.scep.id
  }
}

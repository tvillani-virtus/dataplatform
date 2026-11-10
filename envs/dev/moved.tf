# The lakehouse container used to be defined here in envs/dev; it now comes from
# the platform module (lake_containers), like in every other environment. This
# tells Terraform it's the same container, so it is not deleted and recreated.
# Can be removed once dev has been applied.
moved {
  from = azurerm_storage_container.lakehouse
  to   = module.platform.azurerm_storage_container.lake["lakehouse"]
}

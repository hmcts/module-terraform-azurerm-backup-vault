# ---------------------------------------------------------------------------------------------------------------------
# AZURE BACKUP VAULT
# Creates an Azure Data Protection Backup Vault with immutable backup support
# ---------------------------------------------------------------------------------------------------------------------

resource "azurerm_data_protection_backup_vault" "main" {
  name                = var.name
  resource_group_name = var.resource_group_name
  location            = var.location
  datastore_type      = var.datastore_type
  redundancy          = var.redundancy

  # Cross-region restore only works with GeoRedundant storage
  cross_region_restore_enabled = var.redundancy == "GeoRedundant" ? var.cross_region_restore_enabled : false

  # Immutability settings - default to Unlocked for immutable backups
  immutability = var.immutability

  # Soft delete settings
  soft_delete                = var.soft_delete
  retention_duration_in_days = var.soft_delete == "On" ? var.retention_duration_in_days : null

  # Identity block for SystemAssigned and/or UserAssigned managed identity
  dynamic "identity" {
    for_each = var.enable_system_assigned_identity || length(var.user_assigned_identity_ids) > 0 ? [1] : []
    content {
      type         = local.identity_type
      identity_ids = length(var.user_assigned_identity_ids) > 0 ? var.user_assigned_identity_ids : null
    }
  }

  tags = merge(var.tags, local.common_tags)

  lifecycle {
    # Prevent accidental destruction of immutable vault
    prevent_destroy = false
  }
}

# ---------------------------------------------------------------------------------------------------------------------
# RBAC ROLE ASSIGNMENTS
# Assigns roles to the vault's managed identity on specified resource scopes.
# Common use case: "Reader" on resource groups containing PostgreSQL servers
# that will be enrolled for backup.
# ---------------------------------------------------------------------------------------------------------------------

resource "azurerm_role_assignment" "vault_identity" {
  for_each = var.role_assignments

  scope                = each.value.scope
  role_definition_name = each.value.role_definition_name
  principal_id         = azurerm_data_protection_backup_vault.main.identity[0].principal_id
}

# ---------------------------------------------------------------------------------------------------------------------
# BACKUP POLICY - CRIT4_5 (Criticality 4 and 5 Services)
# Policy for critical services with 8-week retention per MOJ security guidance
# Reference: https://security-guidance.service.justice.gov.uk/system-backup-standard/#retention-schedules
# ---------------------------------------------------------------------------------------------------------------------

resource "azurerm_data_protection_backup_policy_postgresql_flexible_server" "crit4_5" {
  count = var.enable_postgresql_crit4_5_policy ? 1 : 0

  name     = "postgresql-crit4-5"
  vault_id = azurerm_data_protection_backup_vault.main.id

  # Weekly backup schedule (RPO of 7 days as per initiative)
  backup_repeating_time_intervals = [var.crit4_5_backup_schedule]
  time_zone                       = var.crit4_5_timezone

  # Default retention - 8 weeks per MOJ security guidance for high impact services
  default_retention_rule {
    life_cycle {
      duration        = var.crit4_5_default_retention_duration
      data_store_type = "VaultStore"
    }
  }

  # Weekly retention - keep first backup of each week for 3 months
  retention_rule {
    name     = "weekly"
    priority = 20

    life_cycle {
      duration        = var.crit4_5_weekly_retention_duration
      data_store_type = "VaultStore"
    }

    criteria {
      absolute_criteria = "FirstOfWeek"
    }
  }

  # Monthly retention - keep first backup of each month for 12 months (VaultStore long-term retention)
  dynamic "retention_rule" {
    for_each = var.crit4_5_enable_extended_retention ? [1] : []
    content {
      name     = "monthly"
      priority = 15

      life_cycle {
        duration        = var.crit4_5_monthly_retention_duration
        data_store_type = "VaultStore"
      }

      criteria {
        absolute_criteria = "FirstOfMonth"
      }
    }
  }

  # Yearly retention - keep first backup of each year for 3 years (VaultStore long-term retention)
  dynamic "retention_rule" {
    for_each = var.crit4_5_enable_extended_retention ? [1] : []
    content {
      name     = "yearly"
      priority = 10

      life_cycle {
        duration        = var.crit4_5_yearly_retention_duration
        data_store_type = "VaultStore"
      }

      criteria {
        absolute_criteria = "FirstOfYear"
      }
    }
  }
}

# ---------------------------------------------------------------------------------------------------------------------
# BACKUP POLICY - TEST
# Minimal retention policy for testing backup functionality with Plum or other test databases
# This allows validation of backup/restore processes at minimal cost
# ---------------------------------------------------------------------------------------------------------------------

resource "azurerm_data_protection_backup_policy_postgresql_flexible_server" "test" {
  count = var.enable_postgresql_test_policy ? 1 : 0

  name     = "postgresql-test"
  vault_id = azurerm_data_protection_backup_vault.main.id

  # Weekly backup schedule
  backup_repeating_time_intervals = [var.test_backup_schedule]
  time_zone                       = var.test_timezone

  # Minimal retention - 1 week for testing purposes
  default_retention_rule {
    life_cycle {
      duration        = var.test_retention_duration
      data_store_type = "VaultStore"
    }
  }
}

# ---------------------------------------------------------------------------------------------------------------------
# BACKUP POLICY - ADLS CRIT4_5 (Criticality 4 and 5 Services)
# Azure Data Lake Storage vaulted backup policy sharing the crit4_5 retention variables with PostgreSQL (8 weeks +
# extended). Backs up on adls_crit4_5_backup_schedule (default daily at 02:00 UTC).
# All arguments on this resource are ForceNew - changing a crit4_5 variable replaces this policy.
# Retention rule priority is determined by block order (first = highest), matching PostgreSQL priorities 10/15/20.
# ---------------------------------------------------------------------------------------------------------------------

resource "azurerm_data_protection_backup_policy_data_lake_storage" "crit4_5" {
  count = var.enable_adls_crit4_5_policy ? 1 : 0

  name                            = "adls-crit4-5"
  data_protection_backup_vault_id = azurerm_data_protection_backup_vault.main.id

  backup_schedule = [var.adls_crit4_5_backup_schedule]
  time_zone       = var.crit4_5_timezone

  default_retention_duration = var.crit4_5_default_retention_duration

  # Yearly retention - keep first backup of each year (highest priority)
  dynamic "retention_rule" {
    for_each = var.crit4_5_enable_extended_retention ? [1] : []
    content {
      name              = "yearly"
      duration          = var.crit4_5_yearly_retention_duration
      absolute_criteria = "FirstOfYear"
    }
  }

  # Monthly retention - keep first backup of each month
  dynamic "retention_rule" {
    for_each = var.crit4_5_enable_extended_retention ? [1] : []
    content {
      name              = "monthly"
      duration          = var.crit4_5_monthly_retention_duration
      absolute_criteria = "FirstOfMonth"
    }
  }

  # Weekly retention - keep first backup of each week
  retention_rule {
    name              = "weekly"
    duration          = var.crit4_5_weekly_retention_duration
    absolute_criteria = "FirstOfWeek"
  }
}

# ---------------------------------------------------------------------------------------------------------------------
# BACKUP POLICY - ADLS TEST
# Minimal (7 day) retention policy for validating ADLS backup/restore. Because the vault is immutable, recovery points
# cannot be deleted early - this keeps storage cost of test backups to a minimum.
# ---------------------------------------------------------------------------------------------------------------------

resource "azurerm_data_protection_backup_policy_data_lake_storage" "test" {
  count = var.enable_adls_test_policy ? 1 : 0

  name                            = "adls-test"
  data_protection_backup_vault_id = azurerm_data_protection_backup_vault.main.id

  backup_schedule = [var.adls_test_backup_schedule]
  time_zone       = var.test_timezone

  default_retention_duration = var.test_retention_duration
}

# ---------------------------------------------------------------------------------------------------------------------
# BACKUP POLICY - Azure Storage (blob) CRIT4_5 (Criticality 4 and 5 Services)
# Azure Storage (blob) vaulted backup policy
# All arguments on this resource are ForceNew - changing a crit4_5 variable replaces this policy.
# ---------------------------------------------------------------------------------------------------------------------


resource "azurerm_data_protection_backup_policy_blob_storage" "crit4_5" {
  count = var.enable_blob_crit4_5_policy ? 1 : 0

  name     = "blob-crit4-5"
  vault_id = azurerm_data_protection_backup_vault.main.id

  backup_repeating_time_intervals        = [var.blob_crit4_5_backup_schedule]
  time_zone                              = var.crit4_5_timezone
  operational_default_retention_duration = "P7D"
  vault_default_retention_duration       = var.crit4_5_default_retention_duration

  retention_rule {
    name     = "weekly"
    priority = 20

    life_cycle {
      duration        = var.crit4_5_weekly_retention_duration
      data_store_type = "VaultStore"
    }

    criteria {
      absolute_criteria = "FirstOfWeek"
    }
  }

  dynamic "retention_rule" {
    for_each = var.crit4_5_enable_extended_retention ? [1] : []
    content {
      name     = "monthly"
      priority = 15

      life_cycle {
        duration        = var.crit4_5_monthly_retention_duration
        data_store_type = "VaultStore"
      }

      criteria {
        absolute_criteria = "FirstOfMonth"
      }
    }
  }

  dynamic "retention_rule" {
    for_each = var.crit4_5_enable_extended_retention ? [1] : []
    content {
      name     = "yearly"
      priority = 10

      life_cycle {
        duration        = var.crit4_5_yearly_retention_duration
        data_store_type = "VaultStore"
      }

      criteria {
        absolute_criteria = "FirstOfYear"
      }
    }
  }
}

resource "azurerm_data_protection_backup_policy_blob_storage" "test" {
  count = var.enable_blob_test_policy ? 1 : 0

  name     = "blob-test"
  vault_id = azurerm_data_protection_backup_vault.main.id

  backup_repeating_time_intervals        = [var.blob_test_backup_schedule]
  time_zone                              = var.test_timezone
  operational_default_retention_duration = "P7D"
  vault_default_retention_duration       = var.test_retention_duration
}

# ---------------------------------------------------------------------------------------------------------------------
# ALERT NOTIFICATIONS
# The vault raises built-in Azure Backup alerts but sends no notifications. This rule adds action groups to them.
# ---------------------------------------------------------------------------------------------------------------------

resource "azurerm_monitor_alert_processing_rule_action_group" "backup_alerts" {
  count = length(var.alert_action_group_ids) > 0 ? 1 : 0

  name                 = "apr-${var.name}-backup-alerts"
  resource_group_name  = var.resource_group_name
  scopes               = [azurerm_data_protection_backup_vault.main.id]
  add_action_group_ids = distinct([for id in var.alert_action_group_ids : provider::azurerm::normalise_resource_id(id)])
  description          = "Sends the built-in Azure Backup alerts for ${var.name} to the listed action groups."

  condition {
    monitor_service {
      operator = "Equals"
      values   = ["Azure Backup"]
    }
  }

  tags = merge(var.tags, local.common_tags)
}

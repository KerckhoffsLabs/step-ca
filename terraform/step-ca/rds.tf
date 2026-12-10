# step-ca's own PostgreSQL. The `stepca` role and database inside it are created by hand, from a
# pod (docs/production-aws.md, step 4): the instance is private, out of Terraform's reach.

resource "aws_db_subnet_group" "step_ca" {
  name       = "step-ca"
  subnet_ids = local.db_subnet_ids
}

resource "aws_security_group" "db" {
  name        = "step-ca-db"
  description = "step-ca database: PostgreSQL from the cluster only"
  vpc_id      = data.aws_eks_cluster.this.vpc_config[0].vpc_id
}

resource "aws_vpc_security_group_ingress_rule" "postgres" {
  for_each = toset(local.db_allowed_security_group_ids)

  security_group_id            = aws_security_group.db.id
  referenced_security_group_id = each.key
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}

resource "aws_db_instance" "step_ca" {
  identifier        = "step-ca"
  engine            = "postgres"
  engine_version    = var.db_engine_version
  instance_class    = var.db_instance_class
  allocated_storage = var.db_allocated_storage
  storage_encrypted = true

  # The master password is generated and kept by RDS, in Secrets Manager.
  username                    = "postgres"
  manage_master_user_password = true

  db_subnet_group_name   = aws_db_subnet_group.step_ca.name
  vpc_security_group_ids = [aws_security_group.db.id]
  publicly_accessible    = false
  multi_az               = var.db_multi_az

  backup_retention_period   = var.db_backup_retention_days
  copy_tags_to_snapshot     = true
  deletion_protection       = var.db_deletion_protection
  skip_final_snapshot       = false
  final_snapshot_identifier = "step-ca-final"
}

# The password of the `stepca` database role, generated here and written straight to Secrets
# Manager: ephemeral and write-only, so it never lands in Terraform's state. Bump
# secret_string_wo_version to generate a new one.
ephemeral "random_password" "stepca" {
  length  = 32
  special = false
}

resource "aws_secretsmanager_secret" "stepca" {
  name        = "step-ca/db-stepca"
  description = "Password of the stepca role in the step-ca database"
}

resource "aws_secretsmanager_secret_version" "stepca" {
  secret_id                = aws_secretsmanager_secret.stepca.id
  secret_string_wo         = ephemeral.random_password.stepca.result
  secret_string_wo_version = 1
}

# The password of the `stepocsp` database role (only with ocsp_enabled), which step-ocsp reads the
# certificates and revocations with. Created by hand like `stepca`, with SELECT on x509_certs and
# revoked_x509_certs only. Generated and stored like the stepca password: ephemeral, write-only.
ephemeral "random_password" "stepocsp" {
  count = var.ocsp_enabled ? 1 : 0

  length  = 32
  special = false
}

resource "aws_secretsmanager_secret" "stepocsp" {
  count = var.ocsp_enabled ? 1 : 0

  name        = "step-ca/db-stepocsp"
  description = "Password of the stepocsp role in the step-ca database"
}

resource "aws_secretsmanager_secret_version" "stepocsp" {
  count = var.ocsp_enabled ? 1 : 0

  secret_id                = aws_secretsmanager_secret.stepocsp[0].id
  secret_string_wo         = ephemeral.random_password.stepocsp[0].result
  secret_string_wo_version = 1
}

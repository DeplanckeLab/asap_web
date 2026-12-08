require 'open3'

class SlurmAccountService
  # Runs mysql inside the slurmdb container with that container's own credentials (MYSQL_USER /
  # MYSQL_PASSWORD from docker-compose), so no password lives in this code or on a command line.
  # No shell on this side: the SQL is a separate argument, which the container's sh passes through
  # unchanged as "$@". Returns [stdout, stderr, Process::Status].
  MYSQL_IN_CONTAINER = 'MYSQL_PWD="$MYSQL_PASSWORD" exec mysql -u "${MYSQL_USER:-slurm}" slurm_acct_db "$@"'

  def self.mysql(container, *mysql_args)
    Open3.capture3('docker', 'exec', container.to_s, 'sh', '-c', MYSQL_IN_CONTAINER, 'sh', *mysql_args.map(&:to_s))
  end

  def self.account_name_for(user_id)
    "user_#{Integer(user_id)}"
  end

  # MySQL container that holds slurm_acct_db for this ASAP instance.
  # Prefer SLURMDB_CONTAINER when set; otherwise Compose default name
  # "#{COMPOSE_PROJECT_NAME}-slurmdb-1" (never a bare "slurmdb" — that collides across instances).
  def self.slurmdb_container
    explicit = ENV['SLURMDB_CONTAINER'].to_s.strip
    return explicit if explicit.present?

    compose = ENV['COMPOSE_PROJECT_NAME'].to_s.strip
    if compose.empty?
      raise ArgumentError,
            'COMPOSE_PROJECT_NAME or SLURMDB_CONTAINER must be set so SlurmAccountService targets this instance slurmdb'
    end

    "#{compose}-slurmdb-1"
  end

  def self.create_account_for_user(user_id)
    # Check if account already exists
    return true if account_exists?(user_id)

    account_name = account_name_for(user_id)
    container = slurmdb_container

    creation_time = Time.now.to_i
    mod_time = creation_time

    # Insert account into acct_table
    sql = <<~SQL
      INSERT IGNORE INTO acct_table (creation_time, mod_time, deleted, name, description, organization)
      VALUES (#{creation_time}, #{mod_time}, 0, '#{account_name}', 'Account for user #{account_name}', 'asap_cluster');
    SQL
    out, err, status = mysql(container, '-e', sql)

    unless status.success?
      Rails.logger.error("[SlurmAccountService] Failed to create account in database (container=#{container}): #{out}#{err}")
      return false
    end

    # Associations live in {cluster}_assoc_table, created only after the cluster is
    # registered with slurmdbd. Prod may have acct_table rows without that schema yet;
    # with AccountingStorageEnforce=none the account row is enough for --account=.
    assoc_table = cluster_assoc_table_name(container)
    unless assoc_table
      Rails.logger.warn(
        "[SlurmAccountService] Account #{account_name} created in acct_table on #{container}, " \
        'but no cluster assoc table exists yet (register asap_cluster via sacctmgr / init script).'
      )
      return true
    end

    assoc_sql = <<~SQL
      INSERT IGNORE INTO #{assoc_table}
      (creation_time, mod_time, deleted, user, acct, `partition`, parent_acct, lft, rgt, shares, is_def, max_tres_pj, max_tres_pn, max_tres_mins_pj, grp_tres, qos, delta_qos)
      VALUES
      (#{creation_time}, #{mod_time}, 0, 'root', '#{account_name}', '', 'root', 1, 1, 1, 0, '', '', '', '', '', '');
    SQL
    assoc_out, assoc_err, assoc_status = mysql(container, '-e', assoc_sql)
    assoc_result = "#{assoc_out}#{assoc_err}"
    unless assoc_status.success?
      Rails.logger.error(
        "[SlurmAccountService] Account #{account_name} exists but assoc insert into #{assoc_table} failed " \
        "(container=#{container}): #{assoc_result}"
      )
      return false
    end

    true
  rescue => e
    Rails.logger.error("[SlurmAccountService] Failed to create account via database: #{e.message}")
    false
  end

  def self.account_exists?(user_id)
    account_name = account_name_for(user_id)
    container = slurmdb_container
    # -N (no column names), -s (silent), -e (execute); stderr is kept apart from the count.
    out, _err, status = mysql(container, '-Nse', "SELECT COUNT(*) FROM acct_table WHERE name='#{account_name}' AND deleted=0;")
    status.success? && out.strip.to_i > 0
  rescue => e
    Rails.logger.error("[SlurmAccountService] Error checking account: #{e.message}")
    false
  end

  # Returns e.g. "asap_cluster_assoc_table" when that table exists, else nil.
  def self.cluster_assoc_table_name(container = slurmdb_container)
    out, _err, status = mysql(container, '-Nse', "SHOW TABLES LIKE '%\\_assoc_table';")
    tables = out.to_s.split("\n").map(&:strip).reject(&:empty?)
    return nil unless status.success?

    # Prefer asap_cluster_assoc_table when present (canonical ASAP cluster name).
    preferred = 'asap_cluster_assoc_table'
    return preferred if tables.include?(preferred)

    # Otherwise first per-cluster assoc table (exclude generic cluster_assoc_table template name if alone).
    tables.find { |t| t.end_with?('_assoc_table') && t != 'cluster_assoc_table' }
  end
end

terraform {
  required_version = ">= 1.5.0"
  required_providers {}
}

locals {
  hosts    = { for name, host in var.hosts : name => merge(host, { groups = coalescelist(host.groups, ["ungrouped"]) }) }
  groups   = merge({ for group in distinct(flatten([["ungrouped"], [for host in values(local.hosts) : host.groups]])) : group => { vars = {}, groups = [] } }, var.groups)
  playbook = can(regex(".*\\.ya?ml$", var.playbook)) ? var.playbook : "${var.playbook}/main.yml"

  connections = {
    for name, host in local.hosts : name => merge({
      for attribute in [
        "type", "host", "port", "user", "password", "private_key", "certificate", "host_key", "https", "insecure", "use_ntlm", "cacert",
        "bastion_host", "bastion_port", "bastion_user", "bastion_private_key", "bastion_certificate", "bastion_host_key",
        "proxy_scheme", "proxy_host", "proxy_port", "proxy_user_name", "proxy_user_password",
      ] : attribute => try(host.connection[attribute], null)
      }, {
      timeout = try(ceil(sum([
        for part in regexall("([\\d.]+)(ms|h|m|s)", host.connection.timeout) : part[0] * { h = 3600, m = 60, s = 1, ms = 0.001 }[part[1]]
      ])), tonumber(host.connection.timeout), null)
    })
  }

  # Paths use @ROOT@, which the script replaces with its temporary directory
  checking = {
    true  = "-o StrictHostKeyChecking=yes -o UserKnownHostsFile=@ROOT@/known_hosts"
    false = "-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
  }

  # Bastion attributes fall back to the host's ones, like Terraform's connection block
  proxies = {
    for name, conn in local.connections : name => (
      conn.bastion_host != null ? join(" ", compact([
        "ssh -W %h:%p -p ${coalesce(conn.bastion_port, conn.port, 22)}",
        local.checking[conn.bastion_host_key != null],
        try("-i @ROOT@/${sha256(coalesce(conn.bastion_private_key, conn.private_key))}", ""),
        try("-o CertificateFile=@ROOT@/${sha256(coalesce(conn.bastion_certificate, conn.certificate))}", ""),
        "${try("${coalesce(conn.bastion_user, conn.user)}@", "")}${conn.bastion_host}",
      ])) :
      conn.proxy_host != null ? join(" ", compact([
        "nc --proxy-type=${coalesce(conn.proxy_scheme, "http")}",
        try("--proxy-auth='${replace(replace("${conn.proxy_user_name}${try(":${conn.proxy_user_password}", "")}", "%", "%%"), "'", "'\\''")}'", ""),
        "--proxy=${conn.proxy_host}${try(":${conn.proxy_port}", "")}",
        "%h %p",
      ])) : null
    )
  }

  host_vars = {
    for name, conn in local.connections : name => merge(local.hosts[name].vars, { for key, value in {
      ansible_connection        = conn.type
      ansible_host              = conn.host
      ansible_port              = conn.port
      ansible_user              = conn.user
      ansible_password          = conn.password
      ansible_private_key_file  = try("@ROOT@/${sha256(conn.private_key)}", null)
      ansible_host_key_checking = conn.host_key != null
      ansible_ssh_common_args = join(" ", compact([
        local.checking[conn.host_key != null],
        try("-o CertificateFile=@ROOT@/${sha256(conn.certificate)}", ""),
        try("-o ProxyCommand='${replace(local.proxies[name], "'", "'\"'\"'")}'", ""),
      ]))
      ansible_ssh_timeout                  = conn.timeout
      ansible_winrm_connection_timeout     = conn.timeout
      ansible_winrm_scheme                 = try(conn.https ? "https" : "http", null)
      ansible_winrm_server_cert_validation = try(conn.insecure ? "ignore" : "validate", null)
      ansible_winrm_transport              = try(conn.use_ntlm ? "ntlm" : "basic", null)
      ansible_winrm_ca_trust_path          = try("@ROOT@/${sha256(conn.cacert)}", null)
    } : key => value if value != null })
  }

  files = merge(
    {
      for credential in distinct(compact(flatten([
        for conn in values(local.connections) : [conn.private_key, conn.certificate, conn.cacert, conn.bastion_private_key, conn.bastion_certificate]
      ]))) : sha256(credential) => credential
    },
    {
      "inventory.yml" = yamlencode({
        for group_name, group in local.groups : group_name => {
          vars     = group.vars
          children = { for child in group.groups : child => {} }
          hosts    = { for name, host in local.hosts : name => local.host_vars[name] if contains(host.groups, group_name) }
        }
      })
      known_hosts = join("\n", [
        for entry in flatten([
          for name, conn in local.connections : [
            { host = coalesce(conn.host, name), port = conn.port, key = conn.host_key },
            { host = conn.bastion_host, port = try(coalesce(conn.bastion_port, conn.port), null), key = conn.bastion_host_key },
          ]
        ]) : "${entry.port == null || tostring(entry.port) == "22" ? entry.host : "[${entry.host}]:${entry.port}"} ${entry.key}" if entry.key != null
      ])
    },
  )

  # Base64 keeps file contents away from shell expansion
  script = <<-EOT
    umask 077
    ROOT=$(mktemp -d)
    trap 'rm -rf "$ROOT"' EXIT
    ${join("\n", [for name, content in local.files : "base64 -d <<'EOF' | sed \"s#@ROOT@#$ROOT#g\" > \"$ROOT/${name}\"\n${join("\n", regexall(".{1,76}", base64encode("${trimsuffix(content, "\n")}\n")))}\nEOF"])}
    ansible-playbook -i "$ROOT/inventory.yml" "$@" "${local.playbook}"
  EOT
}

# The script is passed in chunks (SCRIPT_0, SCRIPT_1, ...) to stay under the per-variable size limit
resource "terraform_data" "this" {
  triggers_replace = merge(var.triggers, {
    hash         = try(filemd5(var.playbook), md5(join("", [for file in fileset(var.playbook, "**") : filemd5("${var.playbook}/${file}") if !startswith(file, ".")])))
    hosts        = local.hosts
    groups       = local.groups
    script       = local.script
    playbook     = local.playbook
    create_args  = var.create_args
    destroy_args = var.destroy_args
  })

  provisioner "local-exec" {
    when        = create
    quiet       = true
    command     = self.triggers_replace.create_args == null ? "true" : "f=$(mktemp); trap 'rm -f \"$f\"' EXIT; i=0; while printenv SCRIPT_$i; do i=$((i + 1)); done > \"$f\"; bash \"$f\" ${self.triggers_replace.create_args}"
    environment = { for i, lines in chunklist(split("\n", try(nonsensitive(self.triggers_replace.script), self.triggers_replace.script)), 1000) : "SCRIPT_${i}" => join("\n", lines) }
  }

  provisioner "local-exec" {
    when        = destroy
    quiet       = true
    command     = self.triggers_replace.destroy_args == null ? "true" : "f=$(mktemp); trap 'rm -f \"$f\"' EXIT; i=0; while printenv SCRIPT_$i; do i=$((i + 1)); done > \"$f\"; bash \"$f\" ${self.triggers_replace.destroy_args}"
    environment = { for i, lines in chunklist(split("\n", try(nonsensitive(self.triggers_replace.script), self.triggers_replace.script, "")), 1000) : "SCRIPT_${i}" => join("\n", lines) }
  }
}

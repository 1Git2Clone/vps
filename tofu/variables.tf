variable "hcloud_token" {
  description = "Hetzner Cloud API token. Null falls back to $HCLOUD_TOKEN."
  type        = string
  default     = null
  sensitive   = true
}

variable "cloudflare_api_token" {
  description = "Cloudflare API token, scoped Zone:Read + DNS:Edit."
  type        = string
  sensitive   = true
}

variable "cloudflare_zone_id" {
  description = "Cloudflare zone ID for var.domain."
  type        = string
}

variable "domain" {
  description = "Apex domain. Must agree with infra.domain in modules/options.nix."
  type        = string
  default     = "hu-tao.dev"
}

variable "server_name" {
  description = <<-EOT
    Server name as it exists in the Hetzner console. Purely a label; it is NOT
    networking.hostName and NOT the tailnet node name. Kept equal to the live
    value so a plan never proposes a cosmetic rename — config describes what is
    there, it does not nag about naming.
  EOT
  type        = string
  default     = "nixos-16gb-fsn1-1"
}

variable "primary_ip_name" {
  description = <<-EOT
    Label on the primary IP. Defaults to the name Hetzner generated when it was
    created; renaming it would be churn for no behavioural change, and this
    address is the one carrying the mail reputation and PTR — the last thing
    worth touching for aesthetics.
  EOT
  type        = string
  default     = "primary_ip-134632948"
}

variable "primary_ip_v6_name" {
  description = "Label on the IPv6 primary IP, matching what Hetzner generated."
  type        = string
  default     = "primary_ip-147045245"
}

variable "ssh_key_name" {
  description = "Label on the install ssh key, matching what is in the account."
  type        = string
  default     = "hutao@laptop"
}

variable "server_type" {
  description = "Hetzner Cloud server type. cx22 is 2 vCPU / 4 GB."
  type        = string
  default     = "cx22"
}

variable "location" {
  description = <<-EOT
    Hetzner Cloud location. MUST match the location of hcloud_primary_ip.main:
    primary IPs are location-bound, so an fsn1 address cannot be attached to a
    server anywhere else. This is what makes the mail IP handover possible at
    all — both boxes are in fsn1, so 167.233.24.58 and its smtp.hu-tao.dev PTR
    can move between them without DNS, SPF or reputation changing.
  EOT
  type        = string
  default     = "fsn1"
}

variable "bootstrap_image" {
  description = <<-EOT
    Image the server first boots, purely so nixos-anywhere has something to ssh
    into. It kexecs into the NixOS installer and repartitions the disk, so
    nothing from this image survives — it only has to boot and accept the key.
  EOT
  type        = string
  default     = "ubuntu-24.04"
}

variable "ssh_public_key" {
  description = "Public key injected at server creation, used by nixos-anywhere to install."
  type        = string
}

variable "legacy_server_ids" {
  description = <<-EOT
    Servers that share the edge firewall but are NOT managed here — during the
    CX33 -> CX43 migration this is the old box.

    Load-bearing: hcloud_firewall_attachment is authoritative over the whole
    applied_to list, so leaving the old server out of it does not "not manage"
    it, it DETACHES the firewall from a live mail server. Empty this only once
    the old box is retired.

    EMPTY NOW. The CX33 (137766340) was deleted after the migration settled —
    `GET /v1/servers/137766340` is a 404 — and an id in this list is not
    inert once the server is gone: the attachment sends the whole applied_to
    list to the API, so a dead id fails the apply rather than being ignored.
  EOT
  type        = list(number)
  default     = []
}

variable "vps_is_tagged" {
  description = <<-EOT
    Whether the VPS already carries tag:vps. Gates the two deny assertions in
    the tailnet policy's tests block, and exists to break a genuine deadlock.

    THE DEADLOCK. The policy cannot be applied while the VPS is untagged,
    because `autogroup:self:*` still covers it on every port and the deny tests
    say otherwise. And the VPS cannot be tagged while the policy is unapplied,
    because Tailscale refuses to assign a tag that no tagOwners entry defines —
    tag:vps is defined only in the policy waiting to be applied. Neither the
    console nor tailscale_device_tags gets around that; it is the API's rule,
    not a tooling limit.

    So the bootstrap is three steps, once in the life of the tailnet:

      1. tofu apply -var vps_is_tagged=false
         Publishes tagOwners and the tag:vps rules. Changes no access: nothing
         carries the tag yet, so the VPS is still reached through the
         autogroup:self rule exactly as before.
      2. Machines -> vps -> Edit ACL tags -> tag:vps. Now offered, because
         step 1 defined it.
      3. tofu apply
         The deny assertions come back and now hold. This is the apply that
         actually narrows anything.

    Default true, so the un-narrowed policy is never what you get by accident —
    reaching for the weaker one has to be deliberate and visible in the command.
  EOT
  type        = bool
  default     = true
}

variable "split_dns_subdomains" {
  description = <<-EOT
    HALF-PUBLIC names: caddy serves them publicly and again on its tailnet
    listener with their admin paths open. The internet must keep the public
    address, so tailnet devices get the tailnet one from Tailscale split DNS,
    which asks the resolver on the vps. Must agree with splitDnsHosts in
    modules/containers/caddy.nix, which computes the list from the caddy sites.
  EOT
  type        = set(string)
  default     = ["git", "mail", "status"]
}

variable "tailnet_ipv4" {
  description = <<-EOT
    This box's tailscale address, from `tailscale status`. dozzle, grafana,
    music, search and syncthing become A records pointing at it — resolvable
    by anything, reachable only from the tailnet. Empty creates no records.

    ALSO THE `vps` HOST IN THE TAILNET POLICY FILE, which is why the validation
    below arrived alongside tofu/tailscale.tf. Empty is a legitimate answer for
    the DNS records — it simply makes none — and is NOT one for the policy: it
    would render `"vps": ""` and turn every rule keyed on that host into a rule
    about nothing. Silent, and in the permissive direction.
  EOT
  type        = string
  default     = ""

  validation {
    condition     = var.tailnet_ipv4 == "" || can(cidrhost("${var.tailnet_ipv4}/32", 0))
    error_message = "tailnet_ipv4 must be a bare IPv4 address (from `tailscale status`), or empty."
  }
}

variable "tailscale_oauth_client_id" {
  description = <<-EOT
    OAuth client id for the tailnet policy file (tofu/tailscale.tf).

    Created once at admin console -> Settings -> OAuth clients, with the single
    scope `acl` (write). Nothing else: this client rewrites the policy file and
    has no business enumerating devices or minting auth keys.

    NOT marked sensitive, unlike its secret. A client id is an identifier that
    authenticates nothing on its own, and hiding it would only redact it out of
    the plan output, which is the one place it is useful for telling two clients
    apart.

    REQUIRED once tofu/tailscale.tf exists: one state means one provider set, so
    a plan for an unrelated DNS change fails without it.
  EOT
  type        = string
}

variable "tailscale_oauth_client_secret" {
  description = <<-EOT
    The secret half of tailscale_oauth_client_id. Shown exactly once when the
    client is created; if it is lost the client is regenerated rather than
    recovered.
  EOT
  type        = string
  sensitive   = true
}

variable "dkim_cloudflare_key" {
  description = "DKIM public key for the cf2024-1 selector (Cloudflare Email Security)."
  type        = string
}

variable "dkim_default_key" {
  description = <<-EOT
    DKIM public key for the `default` selector. Its PRIVATE half lives in
    secrets.yaml as email/dkim_private_key and is mounted into DMS. The two must
    be halves of the same key or every recipient fails the signature.
  EOT
  type        = string
}

variable "dmarc_rua" {
  description = "DMARC aggregate-report address."
  type        = string
  default     = "mailto:ae711fd0810a4ba289bb16ca5458799d@dmarc-reports.cloudflare.net"
}

variable "bsky_record" {
  type        = string
  description = "Bluesky AT Protocol DID."
}

# Scoped API keys for external systems (see ApiKey).
#
#   bin/rails "api_keys:create[hidrabene,Sistema de devoluções,devolucoes:read]"
#   bin/rails "api_keys:create[hidrabene,Sistema de devoluções,devolucoes:read,1]"   # pin channel_credential 1
#   bin/rails "api_keys:list[hidrabene]"
#   bin/rails "api_keys:revoke[42]"
#
# The raw key is printed ONCE by :create — store it in the consumer's .env.
namespace :api_keys do
  desc "Cria uma chave de API com escopo (mostra o valor uma única vez)"
  task :create, [ :tenant_slug, :name, :scopes, :channel_credential_id ] => :environment do |_t, args|
    tenant = Tenant.find_by!(slug: args[:tenant_slug])
    scopes = args[:scopes].to_s.split(/[\s;|]+/).reject(&:blank?)
    credential = args[:channel_credential_id].present? ? tenant.channel_credentials.find(args[:channel_credential_id]) : nil

    key, raw = ApiKey.generate!(tenant: tenant, name: args[:name], scopes: scopes, channel_credential: credential)
    puts "id=#{key.id} nome=#{key.name} escopos=#{key.scopes.join(',')} credencial=#{key.channel_credential_id || '-'}"
    puts "CHAVE (aparece só agora): #{raw}"
  end

  desc "Lista as chaves de API de um tenant (sem o valor)"
  task :list, [ :tenant_slug ] => :environment do |_t, args|
    tenant = Tenant.find_by!(slug: args[:tenant_slug])
    ApiKey.where(tenant: tenant).order(:id).each do |key|
      state = key.revoked? ? "REVOGADA #{key.revoked_at.iso8601}" : "ativa"
      puts [ key.id, key.name, key.token_prefix + "…", key.scopes.join(","), state,
             "último uso: #{key.last_used_at&.iso8601 || '-'}" ].join(" | ")
    end
  end

  desc "Revoga uma chave de API pelo id"
  task :revoke, [ :id ] => :environment do |_t, args|
    key = ApiKey.find(args[:id])
    key.revoke!
    puts "Chave #{key.id} (#{key.name}) revogada em #{key.revoked_at.iso8601}"
  end
end

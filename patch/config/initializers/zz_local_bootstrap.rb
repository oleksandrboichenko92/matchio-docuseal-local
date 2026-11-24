# frozen_string_literal: true

# LocalBootstrap on server start (after migrate.rb), in the background so template downloads
# do not delay the start. Not in rails runner / console.
Rails.application.config.after_initialize do
  next unless defined?(Puma::Server) && ENV['LOCAL_ADMIN_EMAIL'].present?

  Thread.new do
    Rails.application.executor.wrap { LocalBootstrap.call }
  rescue StandardError => e
    Rails.logger.error("[local bootstrap] failed: #{e.class}: #{e.message}")
  end
end

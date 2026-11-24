# frozen_string_literal: true

# LocalVariableDocuments after a submission is created (before its emails and webhooks are sent).
Rails.application.config.to_prepare do
  hook = LocalVariableDocuments::CreateHook

  unless Submissions::CreateFromSubmitters.singleton_class.include?(hook)
    Submissions::CreateFromSubmitters.singleton_class.prepend(hook)
  end
end

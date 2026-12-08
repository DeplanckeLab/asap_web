# frozen_string_literal: true

require 'test_helper'

# Import progress is only streamed to whoever started the import (or an admin).
class ExternalCatalogImportChannelTest < ActionCable::Channel::TestCase
  setup do
    @owner = register_for_test_cleanup(User.create!(email: "imp_owner_#{SecureRandom.hex(4)}@example.com", password: 'password1234'))
    @other = register_for_test_cleanup(User.create!(email: "imp_other_#{SecureRandom.hex(4)}@example.com", password: 'password1234'))
    ext = "imp#{SecureRandom.hex(4)}"
    @user_import = register_for_test_cleanup(ExternalCatalogCandidate.create!(
      source: 'cellxgene', external_id: ext, provider_tag: 'CELLxGENE', title: "Import #{ext}",
      url: "https://example.com/#{ext}.h5ad", import_status: 'importing', tax_id: 9606, n_obs: 10, n_vars: 10,
      import_user_id: @owner.id
    ))
    @guest_key = "gst#{SecureRandom.hex(3)}"
    gext = "gimp#{SecureRandom.hex(4)}"
    @guest_import = register_for_test_cleanup(ExternalCatalogCandidate.create!(
      source: 'cellxgene', external_id: gext, provider_tag: 'CELLxGENE', title: "Guest import #{gext}",
      url: "https://example.com/#{gext}.h5ad", import_status: 'importing', tax_id: 9606, n_obs: 10, n_vars: 10,
      import_resume_json: { 'sandbox_key_digest' => ExternalCatalogCandidate.sandbox_key_digest(@guest_key) }.to_json
    ))
  end

  teardown { destroy_registered_test_records! }

  test 'other users and guests cannot follow an import' do
    stub_connection current_user: @other, sandbox_key: 'zzz999', remote_ip: '127.0.0.1'
    subscribe candidate_id: @user_import.id
    assert subscription.rejected?

    stub_connection current_user: nil, sandbox_key: 'zzz999', remote_ip: '127.0.0.1'
    subscribe candidate_id: @guest_import.id
    assert subscription.rejected?
  end

  test 'the user or guest session that started the import can follow it' do
    stub_connection current_user: @owner, sandbox_key: nil, remote_ip: '127.0.0.1'
    subscribe candidate_id: @user_import.id
    assert subscription.confirmed?

    stub_connection current_user: nil, sandbox_key: @guest_key, remote_ip: '127.0.0.1'
    subscribe candidate_id: @guest_import.id
    assert subscription.confirmed?
  end

  test 'unknown candidates are rejected' do
    stub_connection current_user: @owner, sandbox_key: nil, remote_ip: '127.0.0.1'
    subscribe candidate_id: 0
    assert subscription.rejected?
  end
end

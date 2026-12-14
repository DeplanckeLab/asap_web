# frozen_string_literal: true

require 'test_helper'
require 'shellwords'

class ProjectS3ArchiveTest < ActiveSupport::TestCase
  # archive! exempts the guided-tour demo project. In a test database Project.guided_tour_demo_project falls back
  # to the first project of the table, which can be the test's own: no project is the demo here.
  setup do
    ProjectS3Archive.singleton_class.class_eval do
      alias_method :__orig_guided_tour_demo_project_id_for_test, :guided_tour_demo_project_id
      define_method(:guided_tour_demo_project_id) { nil }
      private :guided_tour_demo_project_id
    end
  end

  teardown do
    ProjectS3Archive.singleton_class.class_eval do
      alias_method :guided_tour_demo_project_id, :__orig_guided_tour_demo_project_id_for_test
      private :guided_tour_demo_project_id
      remove_method :__orig_guided_tour_demo_project_id_for_test
    end
  end

  test 'broadcast_archive_status publishes to the project ActionCable stream' do
    user = register_for_test_cleanup(
      User.create!(email: "s3bcast_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    project = create_test_project!(user_id: user.id, input_filename: 'input_file.loom')
    payloads = []
    cable_server = ActionCable.server

    cable_server.singleton_class.class_eval do
      alias_method :__orig_broadcast_for_archive_test, :broadcast
    end
    cable_server.define_singleton_method(:broadcast) do |stream, payload|
      payloads << [stream, payload]
      true
    end

    ProjectS3Archive.send(:broadcast_archive_status, project, 'archiving')
    ProjectS3Archive.send(
      :broadcast_archive_status,
      project,
      'archived',
      project_archived: true
    )
    ProjectS3Archive.send(:broadcast_archive_status, project, 'failed')

    assert_equal [
      ["project_#{project.id}", { project_id: project.id, archive_status: 'archiving' }],
      ["project_#{project.id}", { project_id: project.id, archive_status: 'archived', project_archived: true }],
      ["project_#{project.id}", { project_id: project.id, archive_status: 'failed' }]
    ], payloads
  ensure
    if defined?(cable_server) && cable_server
      cable_server.singleton_class.class_eval do
        alias_method :broadcast, :__orig_broadcast_for_archive_test if method_defined?(:__orig_broadcast_for_archive_test)
        remove_method :__orig_broadcast_for_archive_test if method_defined?(:__orig_broadcast_for_archive_test)
      end
    end
  end

  test 'archive returns missing_local_dir when the project directory is absent and S3 has no object' do
    user = register_for_test_cleanup(
      User.create!(email: "s3arch_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    project = create_test_project!(
      user_id: user.id,
      input_filename: 'input_file.loom',
      archive_status_id: 2
    )

    ProjectS3Archive.singleton_class.class_eval do
      alias_method :__orig_mark_archived_from_s3_if_present!, :mark_archived_from_s3_if_present!
      define_method(:mark_archived_from_s3_if_present!) { |*| false }
    end

    result = ProjectS3Archive.archive!(project, s3b: ProjectS3Archive.bucket_config, dry_run: false)
    assert_equal :missing_local_dir, result
    assert_equal 2, project.reload.archive_status_id
  ensure
    ProjectS3Archive.singleton_class.class_eval do
      alias_method :mark_archived_from_s3_if_present!, :__orig_mark_archived_from_s3_if_present!
      remove_method :__orig_mark_archived_from_s3_if_present!
    end
  end

  test 'extract_member_to! pulls one archive member then deletes the temp tgz' do
    user = register_for_test_cleanup(
      User.create!(email: "s3mem_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    project = create_test_project!(user_id: user.id, key: "sm#{SecureRandom.hex(3)}")

    tmp_pack = Pathname.new(Dir.mktmpdir('asap_s3_member_pack'))
    project_tree = tmp_pack.join(project.key, 'parsing')
    FileUtils.mkdir_p(project_tree)
    File.binwrite(project_tree.join('output.loom'), "loom-bytes-#{SecureRandom.hex(8)}")
    archive_src = tmp_pack.join("#{project.key}.tgz")
    cmd = "tar -cf - -C #{Shellwords.escape(tmp_pack.to_s)} #{Shellwords.escape(project.key)} | pigz -9 > #{Shellwords.escape(archive_src.to_s)}"
    `#{cmd}`
    assert $?.success?, 'failed to build test archive'
    assert File.size(archive_src).positive?

    dest = Pathname.new(Dir.mktmpdir('asap_s3_member_dest')).join('out.loom')
    holder = { archive_src: archive_src.to_s, seen: [] }

    Basic.singleton_class.class_eval do
      alias_method :__orig_get_s3_settings, :get_s3_settings
      alias_method :__orig_connect_s3, :connect_s3
      alias_method :__orig_write_file_from_s3, :write_file_from_s3
    end
    Basic.define_singleton_method(:get_s3_settings) { {} }
    Basic.define_singleton_method(:connect_s3) { |*| Object.new }
    Basic.define_singleton_method(:write_file_from_s3) do |_s3, _bucket, _project, filepath|
      FileUtils.cp(holder[:archive_src], filepath)
      holder[:seen] << filepath.to_s
      true
    end

    ProjectS3Archive.extract_member_to!(
      project,
      member_rel: 'parsing/output.loom',
      dest_path: dest
    )

    assert File.exist?(dest)
    assert_equal File.binread(project_tree.join('output.loom')), File.binread(dest)
    holder[:seen].each do |path|
      refute File.exist?(path), "temp archive should be deleted: #{path}"
    end
  ensure
    Basic.singleton_class.class_eval do
      alias_method :get_s3_settings, :__orig_get_s3_settings if method_defined?(:__orig_get_s3_settings) || private_method_defined?(:__orig_get_s3_settings)
      alias_method :connect_s3, :__orig_connect_s3 if method_defined?(:__orig_connect_s3) || private_method_defined?(:__orig_connect_s3)
      alias_method :write_file_from_s3, :__orig_write_file_from_s3 if method_defined?(:__orig_write_file_from_s3) || private_method_defined?(:__orig_write_file_from_s3)
      remove_method :__orig_get_s3_settings if method_defined?(:__orig_get_s3_settings) || private_method_defined?(:__orig_get_s3_settings)
      remove_method :__orig_connect_s3 if method_defined?(:__orig_connect_s3) || private_method_defined?(:__orig_connect_s3)
      remove_method :__orig_write_file_from_s3 if method_defined?(:__orig_write_file_from_s3) || private_method_defined?(:__orig_write_file_from_s3)
    end
    FileUtils.rm_rf(tmp_pack) if defined?(tmp_pack) && tmp_pack
    FileUtils.rm_rf(dest.dirname) if defined?(dest) && dest
  end

  # Temporarily replace singleton methods on +mod+; restores the originals afterwards.
  def with_singleton_stubs(mod, stubs)
    originals = stubs.keys.to_h { |name| [name, mod.method(name)] }
    stubs.each { |name, impl| mod.define_singleton_method(name, impl) }
    yield
  ensure
    originals&.each { |name, m| mod.define_singleton_method(name, m) }
  end

  def with_user_data_dir(dir)
    previous = ENV['USER_DATA_DIR']
    ENV['USER_DATA_DIR'] = dir.to_s
    yield
  ensure
    ENV['USER_DATA_DIR'] = previous
  end

  def build_tgz(src_root, entry, dest)
    out = `bash -o pipefail -c #{Shellwords.escape("tar -cf - -C #{Shellwords.escape(src_root.to_s)} #{Shellwords.escape(entry)} | pigz -9 > #{Shellwords.escape(dest.to_s)}")} 2>&1`
    [$?.success?, out]
  end

  test 'verify_local_archive! accepts a real project archive and rejects empty or foreign ones' do
    project = Struct.new(:key).new("va#{SecureRandom.hex(3)}")
    root = Pathname.new(Dir.mktmpdir('asap_verify_archive'))
    FileUtils.mkdir_p(root.join(project.key, 'parsing'))
    File.binwrite(root.join(project.key, 'parsing', 'output.loom'), SecureRandom.random_bytes(4096))

    good = root.join('good.tgz')
    assert build_tgz(root, project.key, good).first
    assert ProjectS3Archive.verify_local_archive!(project, good)

    empty = root.join('empty.tgz')
    `printf '' | pigz -9 > #{Shellwords.escape(empty.to_s)}`
    err = assert_raises(RuntimeError) { ProjectS3Archive.verify_local_archive!(project, empty) }
    assert_match(/minimum/, err.message)

    FileUtils.mkdir_p(root.join('other', 'x'))
    File.binwrite(root.join('other', 'x', 'f'), SecureRandom.random_bytes(4096))
    foreign = root.join('foreign.tgz')
    assert build_tgz(root, 'other', foreign).first
    err = assert_raises(RuntimeError) { ProjectS3Archive.verify_local_archive!(project, foreign) }
    assert_match(/unexpected entries/, err.message)

    FileUtils.mkdir_p(root.join('dirsonly', project.key, *Array.new(60) { |i| "d#{i}" }))
    dirs_only = root.join('dirs_only.tgz')
    assert build_tgz(root.join('dirsonly'), project.key, dirs_only).first
    err = assert_raises(RuntimeError) { ProjectS3Archive.verify_local_archive!(project, dirs_only) }
    assert_match(/no files|minimum/, err.message)
  ensure
    FileUtils.rm_rf(root) if defined?(root) && root
  end

  test 'archive! does not upload or delete the project when tar fails' do
    skip 'needs a non-root user so chmod 000 blocks reads' if Process.uid.zero?

    user = register_for_test_cleanup(
      User.create!(email: "s3fail_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    project = create_test_project!(user_id: user.id, key: "af#{SecureRandom.hex(3)}", archive_status_id: 1)
    data_root = Pathname.new(Dir.mktmpdir('asap_archive_fail'))
    project_dir = data_root.join(user.id.to_s, project.key)
    FileUtils.mkdir_p(project_dir.join('parsing'))
    File.binwrite(project_dir.join('parsing', 'output.loom'), SecureRandom.random_bytes(8192))
    unreadable = project_dir.join('parsing', 'locked.json')
    File.write(unreadable, '{}')
    File.chmod(0o000, unreadable)

    uploads = []
    with_user_data_dir(data_root) do
      with_singleton_stubs(Basic, write_file_on_s3: ->(*args) { uploads << args; true }) do
        with_singleton_stubs(ProjectS3Archive, include_project_fus: ->(*) { nil },
                                               broadcast_archive_status: ->(*) { nil }) do
          assert_equal :failed, ProjectS3Archive.archive!(project, dry_run: false)
        end
      end
    end

    assert_empty uploads, 'nothing may be uploaded when tar fails'
    assert File.exist?(project_dir.join('parsing', 'output.loom')), 'project data must be kept'
    refute File.exist?("#{project_dir}.tgz"), 'failed archive must not be left next to the project'
    assert_equal 1, project.reload.archive_status_id
  ensure
    File.chmod(0o644, unreadable) if defined?(unreadable) && unreadable && File.exist?(unreadable)
    FileUtils.rm_rf(data_root) if defined?(data_root) && data_root
  end

  test 'unarchive removes a partial extraction and the downloaded archive when extraction fails' do
    user = register_for_test_cleanup(
      User.create!(email: "s3unar_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    project = create_test_project!(user_id: user.id, key: "ua#{SecureRandom.hex(3)}")
    project.update_archive_metadata!(archive_status_id: 3, disk_size_archived: 1)

    pack = Pathname.new(Dir.mktmpdir('asap_unarchive_pack'))
    FileUtils.mkdir_p(pack.join(project.key, 'parsing'))
    # Incompressible data so truncation lands mid-stream after the first members.
    File.binwrite(pack.join(project.key, 'parsing', 'a.bin'), SecureRandom.random_bytes(200_000))
    File.binwrite(pack.join(project.key, 'parsing', 'b.bin'), SecureRandom.random_bytes(200_000))
    full = pack.join('full.tgz')
    assert build_tgz(pack, project.key, full).first
    truncated = pack.join('truncated.tgz')
    File.binwrite(truncated, File.binread(full)[0, File.size(full) * 3 / 4])

    data_root = Pathname.new(Dir.mktmpdir('asap_unarchive_data'))
    project_dir = data_root.join(user.id.to_s, project.key)
    downloaded = data_root.join(user.id.to_s, "#{project.key}.tgz")

    with_user_data_dir(data_root) do
      with_singleton_stubs(Basic,
                           get_s3_settings: -> { {} },
                           connect_s3: ->(*) { Object.new },
                           write_file_from_s3: ->(_s3, _bucket, _p, filepath) { FileUtils.cp(truncated, filepath); true }) do
        assert_equal false, Basic.unarchive(project.key)
      end
    end

    refute File.exist?(project_dir), 'partial extraction must be removed'
    refute File.exist?(downloaded), 'possibly corrupt download must be removed'
    assert_equal 3, project.reload.archive_status_id
  ensure
    FileUtils.rm_rf(pack) if defined?(pack) && pack
    FileUtils.rm_rf(data_root) if defined?(data_root) && data_root
  end

  test 'archive! skips ASAP v1 projects (their data is on asap-old)' do
    project = create_test_project!(key: "lv#{SecureRandom.hex(3)}", version_id: 3)
    uploads = []
    with_singleton_stubs(Basic, write_file_on_s3: ->(*args) { uploads << args; true }) do
      assert_equal :legacy_asap_old, ProjectS3Archive.archive!(project)
    end
    assert_empty uploads
  end
end

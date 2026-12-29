# frozen_string_literal: true

require File.expand_path('../test_helper', __dir__)
require 'socket'

# Goes through the real ruby-openai gem to a fake server on localhost: no call leaves the machine.
class AiWriterTest < Redmine::IntegrationTest
  fixtures :projects, :users, :email_addresses, :roles, :members, :member_roles,
           :trackers, :projects_trackers, :enabled_modules, :issue_statuses,
           :issues, :enumerations, :user_preferences

  def setup
    @issue = Issue.find(1)
    EnabledModule.create!(project: @issue.project, name: 'ai_writer')
    Role.find(1).add_permission! :use_ai_writer
    @field = IssueCustomField.create!(name: 'Prompt', field_format: 'text', is_for_all: true, trackers: Tracker.all)
    CustomValue.create!(custom_field: @field, customized: @issue, value: 'Write about paint')
    configure('openai_api_key' => 'test-key', 'prompt_custom_field_id' => @field.id.to_s)
  end

  def test_the_gem_is_not_loaded_at_boot
    # A new process with every class loaded, like production.
    code = "Rails.application.eager_load!; puts defined?(AiWriterController) ? 'controller' : '-', defined?(OpenAI::Client) ? 'openai' : 'lazy'"
    out = IO.popen([RbConfig.ruby, 'bin/rails', 'runner', '-e', 'test', code], chdir: Rails.root.to_s, err: File::NULL, &:read)

    assert_equal %w[controller lazy], out.split.last(2)
  end

  def test_generate_sends_the_prompt_and_stores_the_answer
    log_user('jsmith', 'jsmith')

    request = with_fake_openai('Generated text') do
      post "/issues/#{@issue.id}/ai_writer/generate"
    end

    assert_response :success
    assert_equal 'Generated text', response.parsed_body['content']
    assert_equal 'Generated text', AiWriterContent.find(response.parsed_body['content_id']).generated_content
    assert_match %r{\APOST /v1/chat/completions}, request
    assert_match(/Authorization: Bearer test-key/i, request)
    assert_includes request, 'Write about paint'
  end

  def test_apply_writes_the_description
    content = AiWriterContent.create!(issue: @issue, author: User.find(2), user_prompt: 'p', system_prompt: 's', generated_content: 'New text')
    log_user('jsmith', 'jsmith')

    post "/issues/#{@issue.id}/ai_writer/apply/#{content.id}"

    assert_response :success
    assert_equal 'New text', @issue.reload.description
  end

  def test_generate_needs_the_permission
    Role.find(1).remove_permission! :use_ai_writer
    log_user('jsmith', 'jsmith')

    post "/issues/#{@issue.id}/ai_writer/generate"

    assert_response :forbidden
  end

  def test_generate_without_a_key_is_refused
    configure('openai_api_key' => '')
    log_user('jsmith', 'jsmith')

    post "/issues/#{@issue.id}/ai_writer/generate"

    assert_response :unprocessable_entity
  end

  private

  def configure(values)
    Setting.plugin_redmine_ai_writer = Setting.plugin_redmine_ai_writer.merge(values)
  end

  # Answers one request with a chat completion. Returns the raw request.
  def with_fake_openai(text)
    require 'openai'
    server = TCPServer.new('127.0.0.1', 0)
    received = +''
    thread = Thread.new do
      socket = server.accept
      received << socket.gets until received.end_with?("\r\n\r\n")
      received << socket.read(received[/content-length: (\d+)/i, 1].to_i).force_encoding('UTF-8')
      body = { choices: [{ message: { role: 'assistant', content: text } }] }.to_json
      socket.write "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}"
      socket.close
    end
    old = OpenAI.configuration.uri_base
    OpenAI.configuration.uri_base = "http://127.0.0.1:#{server.addr[1]}/"
    yield
    thread.join(5)
    received
  ensure
    OpenAI.configuration.uri_base = old if old
    thread&.kill
    server&.close
  end
end

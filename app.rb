# frozen_string_literal: true

$stdout.sync = true
$stderr.sync = true

require 'bundler/setup'
require 'dotenv/load'
require 'securerandom'
require 'logger'
require 'socket'
require 'sinatra/base'
require 'rack/session'
require 'faye/websocket'
require 'puma'
require 'puma/server'
require 'json'
require_relative 'lib/database'
require_relative 'lib/gemini_bridge'
require_relative 'gemini_evaluator'
require_relative 'lib/interview_data'

puts "[App] AppDatabase.find_user_by_id source: #{AppDatabase.method(:find_user_by_id).source_location.inspect}"

class LiveDemoApp < Sinatra::Base
  set :root, __dir__
  set :public_folder, File.expand_path('public', __dir__)
  set :static, true

  use Rack::Session::Cookie,
      key: 'interview_app.session',
      path: '/',
      expire_after: 60 * 60 * 24 * 14,
      secret: ENV.fetch('SESSION_SECRET') { 'interview_app_session_secret_key_for_local_dev_2026_0123456789abcdef0123456789abcdef' }

  VALID_MODES = %w[practice real].freeze
  VALID_DIFFICULTIES = %w[easy normal hard].freeze

  def self.normalize_mode(value)
    mode = value.to_s
    VALID_MODES.include?(mode) ? mode : 'practice'
  end

  def self.normalize_difficulty(value)
    difficulty = value.to_s.downcase
    VALID_DIFFICULTIES.include?(difficulty) ? difficulty : 'normal'
  end

  def self.safe_return_to(value, default = '/modes')
    candidate = value.to_s
    if candidate.start_with?('/') && !candidate.start_with?('//')
      candidate
    else
      default
    end
  end

  configure :development do
    set :host_authorization, { permitted_hosts: [] }
  end

  configure do
    begin
      db = AppDatabase.connection
      db.close
    rescue => e
      warn "[LiveDemoApp] Database init warning: #{e.message}"
    end
  end

  helpers do
    def current_user
      return @current_user if defined?(@current_user) && !@current_user.nil?
      user_id = session[:user_id]
      puts "[Auth] current_user lookup: session[:user_id]=#{user_id.inspect}"
      @current_user = user_id ? AppDatabase.find_user_by_id(user_id) : nil
      puts "[Auth] current_user result: #{@current_user.inspect}"
      @current_user
    end

    def logged_in?
      !current_user.nil?
    end
  end

  before do
    @current_user = nil
  end

  get '/' do
    @user = current_user
    if !logged_in? && !session[:level_checked]
      redirect '/level-check'
    end
    erb :index
  end

  get '/language' do
    @user = current_user
    @return_to = self.class.safe_return_to(params[:return_to], '/modes')
    erb :language
  end

  get '/modes' do
    @user = current_user
    if !logged_in? && !session[:level_checked]
      redirect '/level-check'
    end
    erb :modes
  end

  # 初回ユーザー向け：日本語レベル測定＆目標設定ガイド
  get '/level-check' do
    @user = current_user
    session[:level_checked] = true
    erb :level_check
  end

  # 実績ノートページ：目標達成率・次のランクまでの目標・面接評価記録
  get '/progress' do
    @user = current_user
    @evaluations = logged_in? ? AppDatabase.list_evaluations(@user['id']) : []
    erb :progress
  end

  # ログインユーザーの日本語レベル・次の目標・実績ノートの進捗を保存
  post '/api/progress' do
    content_type :json

    unless logged_in?
      status 401
      return { ok: false, error: 'ログインが必要です' }.to_json
    end

    payload = begin
      JSON.parse(request.body.read)
    rescue JSON::ParserError
      {}
    end

    begin
      updated_user = AppDatabase.update_user_learning_state(
        user_id: current_user['id'],
        japanese_rank: payload['japanese_rank'],
        japanese_jlpt: payload['japanese_jlpt'],
        next_goal_text: payload['next_goal_text'],
        next_goal_json: payload['next_goal_json'],
        progress_data: payload['progress_data']
      )
      @current_user = updated_user

      {
        ok: true,
        user: {
          id: updated_user['id'],
          japanese_rank: updated_user['japanese_rank'],
          japanese_jlpt: updated_user['japanese_jlpt'],
          next_goal_text: updated_user['next_goal_text'],
          next_goal_json: updated_user['next_goal_json'],
          progress_data: updated_user['progress_data']
        }
      }.to_json
    rescue => e
      status 422
      { ok: false, error: e.message }.to_json
    end
  end

  # 新規登録（メアド＋パスワード＋名前を必須とし、他項目は後からマイページで編集）
  get '/signup' do
    redirect '/mypage' if logged_in?
    @error = nil
    @form_email = ''
    @form_name = ''
    erb :signup
  end

  post '/signup' do
    @form_email = params[:email].to_s
    @form_name = params[:name].to_s
    password = params[:password].to_s
    password_confirmation = params[:password_confirmation].to_s

    begin
      raise ArgumentError, '確認用パスワードが一致しません' if password != password_confirmation

      user = AppDatabase.create_user(
        email: @form_email,
        password: password,
        name: @form_name
      )
      session[:user_id] = user['id']
      @current_user = nil
      puts "[Auth] Signup success: user_id=#{user['id']} email=#{user['email']} session_user_id=#{session[:user_id].inspect}"
      redirect '/mypage?welcome=1'
    rescue => e
      warn "[Auth] Signup failed: #{e.class} - #{e.message}"
      status 422
      @error = e.message
      erb :signup
    end
  end

  # ログイン
  get '/login' do
    redirect '/mypage' if logged_in?
    @error = nil
    @form_email = ''
    @return_to = params[:return_to].to_s
    erb :login
  end

  post '/login' do
    @form_email = params[:email].to_s
    password = params[:password].to_s
    return_to = params[:return_to].to_s

    user = AppDatabase.authenticate_user(email: @form_email, password: password)
    if user
      session[:user_id] = user['id']
      @current_user = nil
      target = self.class.safe_return_to(return_to, '/mypage')
      puts "[Auth] Login success: user_id=#{user['id']} session_user_id=#{session[:user_id].inspect} -> redirect #{target}"
      redirect target
    else
      puts "[Auth] Login failed for email=#{@form_email.inspect}"
      status 401
      @error = 'メールアドレスまたはパスワードが正しくありません。'
      @return_to = return_to
      erb :login
    end
  end

  # ログアウト
  post '/logout' do
    session.delete(:user_id)
    @current_user = nil
    redirect '/'
  end

  get '/logout' do
    session.delete(:user_id)
    @current_user = nil
    redirect '/'
  end

  # マイページ（プロフィール編集＆過去の評価一覧）
  get '/mypage' do
    puts "[Auth] GET /mypage session[:user_id]=#{session[:user_id].inspect} logged_in?=#{logged_in?}"
    redirect '/login?return_to=/mypage' unless logged_in?
    @user = current_user
    @evaluations = AppDatabase.list_evaluations(@user['id'])
    @notice = params[:welcome] == '1' ? 'アカウント登録が完了しました！プロフィールや評価履歴を確認できます。' : nil
    @error = nil
    erb :mypage
  end

  post '/mypage/profile' do
    redirect '/login?return_to=/mypage' unless logged_in?
    @user = current_user
    @evaluations = AppDatabase.list_evaluations(@user['id'])

    begin
      @user = AppDatabase.update_profile(
        user_id: @user['id'],
        name: params[:name],
        country_of_origin: params[:country_of_origin],
        native_language: params[:native_language],
        years_in_japan: params[:years_in_japan],
        target_department: params[:target_department]
      )
      @current_user = @user
      @notice = 'プロフィールを更新しました。'
      @error = nil
    rescue => e
      status 422
      @error = e.message
      @notice = nil
    end

    erb :mypage
  end

  # 難易度選択画面（モードのパラメータを受け渡す）
  get '/difficulty' do
    @user = current_user
    @mode = self.class.normalize_mode(params[:mode])
    erb :difficulty
  end

  get '/interview' do
    @user = current_user
    @mode = self.class.normalize_mode(params[:mode])
    @difficulty = self.class.normalize_difficulty(params[:difficulty])
    erb :interview
  end

  get '/ws' do
    if Faye::WebSocket.websocket?(request.env)
      ws = Faye::WebSocket.new(request.env, nil, { ping: 20 })
      logger = Logger.new($stdout)
      logger.level = Logger::DEBUG

      mode = self.class.normalize_mode(params[:mode])
      difficulty = self.class.normalize_difficulty(params[:difficulty])

      # セッションからログイン中ユーザーを取得（未ログイン時は nil のまま既存挙動を維持）
      session_user_id = request.env['rack.session'] && request.env['rack.session'][:user_id]
      user_profile = session_user_id ? AppDatabase.find_user_by_id(session_user_id) : nil

      save_callback = if user_profile
        proc do |user_id:, mode:, difficulty:, score_text:, advice_text:|
          AppDatabase.save_evaluation(
            user_id: user_id,
            mode: mode,
            difficulty: difficulty,
            score_text: score_text,
            advice_text: advice_text
          )
        end
      end

      bridge = GeminiBridge.new(ws, {
        logger: logger,
        mode: mode,
        difficulty: difficulty,
        user_id: user_profile ? user_profile['id'] : nil,
        user_profile: user_profile,
        on_evaluation_saved: save_callback
      })

      if request.env['rack.hijack_io']
        begin
          request.env['rack.hijack_io'].setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
        rescue => e
          # Ignore if socket options unsupported
        end
      end

      ws.on :open do |_event|
        puts "[LiveDemoApp] Browser client connected via WebSocket"
        bridge.start
      end

      ws.on :message do |event|
        bridge.handle_browser_message(event.data)
      end

      ws.on :close do |event|
        puts "[LiveDemoApp] Browser client disconnected (#{event.code}: #{event.reason})"
        bridge.close
        ws = nil
      end

      ws.rack_response
    else
      [400, { 'content-type' => 'text/plain' }, ['WebSocket connection required at /ws']]
    end
  end

  # 面接の会話ログを受け取り、評価結果をJSONで返す
  post '/evaluate' do
    content_type :json

    payload = begin
      JSON.parse(request.body.read)
    rescue JSON::ParserError
      {}
    end

    transcript = Array(payload['transcript']).map do |entry|
      {
        role: entry['role'].to_s,
        text: entry['text'].to_s
      }
    end

    if transcript.empty?
      status 400
      return { error: 'transcript が空です' }.to_json
    end

    result = GeminiEvaluator.evaluate(transcript)
    saved = false
    if logged_in?
      begin
        AppDatabase.save_evaluation(
          user_id: current_user['id'],
          mode: self.class.normalize_mode(payload['mode']),
          difficulty: self.class.normalize_difficulty(payload['difficulty']),
          score_text: result[:score_text] || result['score_text'] || '',
          advice_text: result[:advice_text] || result['advice_text'] || ''
        )
        saved = true
      rescue => e
        warn "[LiveDemoApp] Failed to save evaluation on /evaluate: #{e.message}"
      end
    end

    { type: 'evaluation', saved: saved, result: result }.to_json
  end

  # 単語帳モード: 面接で頻出する用語＋ユーザー登録単語を返す
  get '/vocabulary' do
    @user = current_user
    @vocab_notice = session.delete(:vocab_notice)
    @vocab_error = session.delete(:vocab_error)

    custom_items = if logged_in?
      AppDatabase.list_vocabulary_items(@user['id']).map do |row|
        {
          id: "custom_#{row['id']}",
          word: row['word'],
          reading: row['reading'],
          meaning: row['meaning'],
          example: row['example'].to_s.empty? ? nil : row['example'],
          custom: true
        }
      end
    else
      []
    end

    @vocabulary = custom_items + InterviewData.vocabulary
    erb :vocabulary
  end

  # 単語帳モード: ユーザー自身が単語と意味を登録
  post '/vocabulary' do
    unless logged_in?
      session[:vocab_error] = '単語を登録するにはログインしてください。'
      redirect '/login?return_to=/vocabulary'
    end

    begin
      AppDatabase.create_vocabulary_item(
        user_id: current_user['id'],
        word: params[:word],
        reading: params[:reading],
        meaning: params[:meaning],
        example: params[:example]
      )
      session[:vocab_notice] = '単語を登録しました！'
    rescue => e
      session[:vocab_error] = e.message
    end

    redirect '/vocabulary'
  end

  # 並び替えモード: 面接マナーの並べ替え問題を返す
  get '/ordering' do
    @ordering_sets = InterviewData.ordering_sets
    erb :ordering
  end

  # Health check endpoint
  get '/health' do
    content_type :json
    { status: 'ok', time: Time.now.iso8601 }.to_json
  end
end

if __FILE__ == $PROGRAM_NAME
  port = (ENV['PORT'] || 4567).to_i
  host = ENV['HOST'] || '0.0.0.0'
  pid_file = File.expand_path('.server.pid', __dir__)

  File.write(pid_file, Process.pid.to_s)
  puts "[LiveDemoApp] Server PID: #{Process.pid} saved to #{pid_file}"

  at_exit do
    File.delete(pid_file) if File.exist?(pid_file)
    puts "[LiveDemoApp] Cleaned up PID file"
  end

  app = LiveDemoApp.new
  server = Puma::Server.new(app)
  server.add_tcp_listener(host, port)

  %i[INT TERM].each do |signal|
    Signal.trap(signal) do
      puts "\n[LiveDemoApp] Shutting down gracefully..."
      server.stop(true)
      exit 0
    end
  rescue ArgumentError
    # Some signals might not be supported on Windows
  end

  puts "========================================================="
  puts " URL: http://localhost:#{port}"
  puts " PID: #{Process.pid}"
  puts " Press Ctrl+C or run 'ruby kill_app.rb' to stop."
  puts "========================================================="

  begin
    server.run.join
  rescue Interrupt
    puts "\n[LiveDemoApp] Server stopped by user."
  end
end

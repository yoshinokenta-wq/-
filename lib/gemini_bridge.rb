# frozen_string_literal: true

require 'json'
require 'websocket-client-simple'
require 'logger'
require 'eventmachine'
require 'net/http'
require 'uri'

class GeminiBridge
  GEMINI_HOST = 'generativelanguage.googleapis.com'
  GEMINI_PATH = '/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent'
  DEFAULT_MODEL = 'models/gemini-3.8-live'
  DEFAULT_VOICE = 'Puck'

  TOTAL_QUESTIONS = 5

  MODE_LABELS = {
    'practice' => '練習モード',
    'real' => '本番モード'
  }.freeze

  def self.load_prompt(file_name)
    path = File.join(__dir__, '..', 'prompts', file_name)
    File.exist?(path) ? File.read(path, encoding: 'utf-8').strip : nil
  rescue StandardError
    nil
  end

  # 面接官のベースプロンプト
  def self.default_system_prompt
    load_prompt('interviewer.txt') ||
      'あなたは企業の採用面接官です。応募者に対する模擬面接を行ってください。' \
      '実際の面接らしく、まずは自己紹介や志望動機などの質問を1つずつ投げかけてください。'
  end

  attr_reader :browser_ws, :gemini_client, :is_open, :setup_completed, :user_id, :user_profile

  def initialize(browser_ws, options = {})
    @browser_ws = browser_ws
    @api_key = options[:api_key] || ENV['GEMINI_API_KEY']
    @model = format_model_name(options[:model] || ENV['GEMINI_MODEL'] || DEFAULT_MODEL)
    @voice = options[:voice] || ENV['GEMINI_VOICE'] || DEFAULT_VOICE
    @mode = (options[:mode] || ENV['GEMINI_MODE'] || 'practice').to_s
    @difficulty = (options[:difficulty] || ENV['GEMINI_DIFFICULTY'] || 'normal').to_s.downcase
    @user_id = options[:user_id]
    @user_profile = options[:user_profile]
    @on_evaluation_saved = options[:on_evaluation_saved]
    @system_prompt = options[:system_prompt] || build_system_prompt
    @logger = options[:logger] || Logger.new($stdout)
    @gemini_client = nil
    @is_open = false
    @setup_completed = false
    @activity_started = false
    @audio_chunks_sent = 0
    @mock_mode = options[:mock_mode] || false
    @evaluation_sent = false
    @conversation_history = []
  end

  def mode
    @mode
  end

  def difficulty
    @difficulty
  end

  def difficulty_rule
    case @difficulty
    when 'easy'
      'やさしい入門レベル。1〜2文で答えられる具体的な話題（趣味、部活など）に絞った質問にする。'
    when 'hard'
      '難しいレベル。"Why"を掘り下げる抽象的な質問や、考えを聞かせる質問を中心にする。'
    else
      '一般的な高校入試レベル。志望理由や中学での経験を絡めた質問にする。'
    end
  end

  def mode_instruction
    if @mode == 'real'
      "実際の入試と同じように、#{TOTAL_QUESTIONS}問を順番に出題してください。" \
        '途中のコメント・評価・助言は一切しないでください。' \
        '最後に「以上、本日の面接は終わりました。ありがとうございました。」と伝えてください。'
    else
      '1問ごとに、相手の回答を短い言葉で受け止めたうえで、次の質問に進んでください。' \
        '相手が詰まっても答えを急かさないでください。'
    end
  end

  def build_user_profile_section
    return nil unless @user_profile.is_a?(Hash)

    name = @user_profile['name'].to_s.strip
    country = @user_profile['country_of_origin'].to_s.strip
    language = @user_profile['native_language'].to_s.strip
    years = @user_profile['years_in_japan'].to_s.strip
    department = @user_profile['target_department'].to_s.strip

    lines = ['【応募者プロフィール情報】']
    lines << "名前: #{name}（面接中は「#{name}さん」など適切な呼び方で話しかけてください）" unless name.empty?
    lines << "出身国: #{country}" unless country.empty?
    lines << "母国語: #{language}" unless language.empty?
    lines << "在日年数: #{years}" unless years.empty?
    lines << "志望校の学科: #{department}" unless department.empty?
    return nil if lines.size == 1

    lines << '※これらのプロフィール背景も踏まえ、志望学科や日本語・在日経験に沿った自然な質問や対応を行ってください。'
    lines.join("\n")
  end

  def build_system_prompt
    base = self.class.default_system_prompt
    mode_label = MODE_LABELS.fetch(@mode, '練習モード')

    conditions = [
      '【今回の面接条件】',
      "モード: #{mode_label}",
      "難易度: #{@difficulty.upcase}",
      "総質問数: #{TOTAL_QUESTIONS}問",
      '',
      "【難易度の指針】#{difficulty_rule}",
      "【#{mode_label}の進め方】#{mode_instruction}"
    ]

    profile_section = build_user_profile_section
    parts = [base, conditions.join("\n")]
    parts << profile_section if profile_section

    parts.join("\n\n")
  end

  def start
    if @mock_mode || @api_key.nil? || @api_key.strip.empty?
      @logger.warn('[GeminiBridge] No GEMINI_API_KEY provided or mock_mode enabled. Operating in mock mode.')
      start_mock_session
      return
    end

    connect_to_gemini
  end

  def handle_browser_message(raw_data)
    begin
      data = JSON.parse(raw_data)
    rescue JSON::ParserError => e
      @logger.error("[GeminiBridge] JSON parse error from browser: #{e.message}")
      return
    end

    case data['type']
    when 'audio'
      mime_type = data['mimeType'] || 'audio/pcm;rate=16000'
      send_audio_to_gemini(data['data'], mime_type)
    when 'turn_complete'
      send_turn_complete_to_gemini
    when 'text'
      send_text_to_gemini(data['text'])
    when 'stop', 'end_call'
      send_evaluation_to_browser
    else
      @logger.warn("[GeminiBridge] Unknown message type from browser: #{data['type']}")
    end
  end

  def send_audio_to_gemini(base64_audio, mime_type = 'audio/pcm;rate=16000')
    return unless @is_open && @gemini_client && @setup_completed

    @audio_chunks_sent = (@audio_chunks_sent || 0) + 1

    unless @activity_started
      @activity_started = true
      safe_send({ realtimeInput: { activityStart: {} } }.to_json)
    end

    payload = {
      realtimeInput: {
        audio: {
          mimeType: mime_type,
          data: base64_audio
        }
      }
    }
    safe_send(payload.to_json)
  end

  def send_turn_complete_to_gemini
    return unless @is_open && @gemini_client && @setup_completed

    @activity_started = false
    @audio_chunks_sent = 0
    safe_send({ realtimeInput: { activityEnd: {} } }.to_json)
  end

  def send_text_to_gemini(text)
    return unless @is_open && @gemini_client
    return if text.nil? || text.strip.empty?

    @conversation_history << { role: 'user', text: text.strip }

    payload = {
      clientContent: {
        turns: [
          {
            role: 'user',
            parts: [{ text: text.strip }]
          }
        ],
        turnComplete: true
      }
    }
    safe_send(payload.to_json)
  end

  def close
    @is_open = false
    if @gemini_client
      begin
        @gemini_client.close
      rescue => e
        @logger.error("[GeminiBridge] Error closing gemini client: #{e.message}")
      end
      @gemini_client = nil
    end
  end

  def build_setup_payload
    {
      setup: {
        model: @model,
        generationConfig: {
          responseModalities: ['AUDIO'],
          speechConfig: {
            voiceConfig: {
              prebuiltVoiceConfig: {
                voiceName: @voice
              }
            },
            languageCode: 'ja-JP'
          }
        },
        realtimeInputConfig: {
          automaticActivityDetection: {
            disabled: true
          },
          activityHandling: 'START_OF_ACTIVITY_INTERRUPTS'
        },
        inputAudioTranscription: {},
        outputAudioTranscription: {},
        systemInstruction: {
          parts: [
            { text: @system_prompt }
          ]
        }
      }
    }
  end

  def build_initial_trigger_payload
    {
      clientContent: {
        turns: [
          {
            role: 'user',
            parts: [
              { text: 'それでは模擬面接を始めます。最初の質問をしてください。' }
            ]
          }
        ],
        turnComplete: true
      }
    }
  end

  def on_gemini_open
    @is_open = true
    @logger.info('[GeminiBridge] Gemini Live WebSocket opened. Sending setup...')
    safe_send(build_setup_payload.to_json)
    notify_browser({ type: 'status', message: '面接の準備をしています...' })
  end

  def on_gemini_message(raw_data)
    begin
      parsed = JSON.parse(raw_data)
    rescue JSON::ParserError
      return
    end

    if parsed.key?('error')
      err_msg = parsed['error']['message'] || parsed['error'].to_s
      @logger.error("[GeminiBridge] Error from Gemini API: #{err_msg}")
      return
    end

    if parsed.key?('setupComplete')
      @setup_completed = true
      notify_browser({ type: 'setup_complete', message: '面接官が接続しました。まもなく質問が始まります...' })
      safe_send(build_initial_trigger_payload.to_json)
      return
    end

    if parsed.key?('serverContent')
      server_content = parsed['serverContent']
      model_turn = server_content['modelTurn']
      interrupted = server_content['interrupted'] || false
      turn_complete = server_content['turnComplete'] || false

      user_transcript = server_content.dig('inputTranscription', 'text') ||
                        server_content.dig('interimInputTranscription', 'text')
      model_transcript = server_content.dig('outputTranscription', 'text')

      if user_transcript && !user_transcript.strip.empty?
        @conversation_history << { role: 'user', text: user_transcript.strip }
      end

      audio_parts = []
      text_parts = []

      if model_turn && model_turn['parts']
        model_turn['parts'].each do |part|
          text_parts << part['text'] if part.key?('text')
          if part.key?('inlineData') && part['inlineData']['data']
            audio_parts << {
              mimeType: part['inlineData']['mimeType'],
              data: part['inlineData']['data']
            }
          end
        end
      end

      response_text = text_parts.join('')
      response_text = model_transcript if response_text.empty? && model_transcript

      if response_text && !response_text.strip.empty?
        @conversation_history << { role: 'model', text: response_text.strip }
      end

      notify_browser({
        type: 'gemini_response',
        audio_chunks: audio_parts,
        text: response_text,
        user_transcript: user_transcript,
        interrupted: interrupted,
        turn_complete: turn_complete
      })
    end
  end

  def on_gemini_close(e)
    @is_open = false
  end

  def on_gemini_error(e)
    @logger.error("[GeminiBridge] Gemini WebSocket error: #{e}")
  end

  private

  def send_evaluation_to_browser
    return if @evaluation_sent
    @evaluation_sent = true
    @logger.info('[GeminiBridge] Call ended by user. Requesting evaluation from Gemini...')

    Thread.new do
      begin
        eval_rules = self.class.load_prompt('evaluation.txt') ||
          '面接のやり取りを評価し、採点結果と具体的なアドバイスを作成してください。'

        transcript_text = @conversation_history.map do |h|
          speaker = h[:role] == 'user' ? '応募者' : '面接官'
          "#{speaker}: #{h[:text]}"
        end.join("\n")

        if transcript_text.strip.empty?
          transcript_text = '（会話ログがありませんでした）'
        end

        score_text, advice_text = fetch_evaluation_from_gemini(eval_rules, transcript_text)

        saved = false
        if @user_id && @on_evaluation_saved
          begin
            @on_evaluation_saved.call(
              user_id: @user_id,
              mode: @mode,
              difficulty: @difficulty,
              score_text: score_text,
              advice_text: advice_text
            )
            saved = true
          rescue => save_err
            @logger.error("[GeminiBridge] Failed to save evaluation: #{save_err.message}")
          end
        end

        notify_browser({
          type: 'evaluation',
          saved: saved,
          result: {
            score_text: score_text,
            advice_text: advice_text
          }
        })
      rescue => e
        @logger.error("[GeminiBridge] Error in background evaluation thread: #{e.class} - #{e.message}")
        notify_browser({
          type: 'evaluation',
          saved: false,
          result: {
            score_text: '評価の取得中にエラーが発生しました。',
            advice_text: "サーバーログをご確認ください（#{e.message}）。"
          }
        })
      end
    end
  end

  # Gemini REST API で評価を生成する
  def fetch_evaluation_from_gemini(eval_rules, transcript_text)
    raise 'GEMINI_API_KEY が設定されていません' if @api_key.nil? || @api_key.strip.empty?

    eval_models = []
    eval_models << ENV['GEMINI_EVAL_MODEL'].strip if ENV['GEMINI_EVAL_MODEL'] && !ENV['GEMINI_EVAL_MODEL'].strip.empty?
    eval_models.concat(['gemini-3.8-flash', 'gemini-3.5-flash-lite'])
    eval_models.uniq!

    prompt = <<~PROMPT
      #{eval_rules}

      以下は面接における「面接官」と「応募者」の対話ログです。
      この内容を評価し、必ず次のJSON形式のみで出力してください（コードブロックや余計な前置きは不要です）。
      {
        "score_text": "採点結果や評価項目をまとめた文章",
        "advice_text": "改善点や具体的なアドバイスをまとめた文章"
      }

      【対話ログ】
      #{transcript_text}
    PROMPT

    body = {
      contents: [
        {
          role: 'user',
          parts: [{ text: prompt }]
        }
      ],
      generationConfig: {
        responseMimeType: 'application/json'
      }
    }

    last_error = nil

    eval_models.each do |eval_model|
      model_name = eval_model.sub(/\Amodels\//, '')
      uri = URI("https://generativelanguage.googleapis.com/v1beta/models/#{model_name}:generateContent?key=#{@api_key}")
      @logger.info("[GeminiBridge] Requesting evaluation from Gemini model: #{model_name}")

      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = true
      http.read_timeout = 45
      http.open_timeout = 10

      request = Net::HTTP::Post.new(uri.request_uri, 'Content-Type' => 'application/json')
      request.body = body.to_json

      begin
        res = http.request(request)
        unless res.is_a?(Net::HTTPSuccess)
          last_error = "HTTP #{res.code}: #{res.body}"
          @logger.warn("[GeminiBridge] Evaluation failed on #{model_name} (#{last_error})")
          next
        end

        data = JSON.parse(res.body)
        raw_text = data.dig('candidates', 0, 'content', 'parts', 0, 'text').to_s.strip
        raise 'Geminiからの評価テキストが空でした' if raw_text.empty?

        parsed = parse_evaluation_json(raw_text)
        score = parsed['score_text'].to_s.strip
        advice = parsed['advice_text'].to_s.strip

        if score.empty? && advice.empty?
          return ['評価結果', raw_text]
        end

        return [
          score.empty? ? '採点結果の記載がありませんでした。' : score,
          advice.empty? ? 'アドバイスの記載がありませんでした。' : advice
        ]
      rescue => e
        last_error = "#{e.class}: #{e.message}"
        @logger.warn("[GeminiBridge] Error during evaluation on #{model_name}: #{last_error}")
      end
    end

    raise "全モデルで評価生成に失敗しました（#{last_error}）"
  end

  def parse_evaluation_json(raw_text)
    cleaned = raw_text.gsub(/\A```(?:json)?\s*/i, '').gsub(/\s*```\z/, '').strip
    JSON.parse(cleaned)
  rescue JSON::ParserError
    if (match = raw_text.match(/\{.*\}/m))
      JSON.parse(match[0])
    else
      { 'score_text' => '', 'advice_text' => raw_text }
    end
  end

  def format_model_name(model)
    model = model.to_s.strip
    if model.start_with?('models/')
      model
    else
      "models/#{model}"
    end
  end

  def connect_to_gemini
    url = "wss://#{GEMINI_HOST}#{GEMINI_PATH}?key=#{@api_key}"
    bridge = self

    begin
      @gemini_client = WebSocket::Client::Simple.connect(url)
    rescue => e
      @logger.error("[GeminiBridge] Failed to connect to Gemini Live: #{e.message}")
      return
    end

    @gemini_client.on :open do
      bridge.on_gemini_open
    end

    @gemini_client.on :message do |msg|
      bridge.on_gemini_message(msg.data)
    end

    @gemini_client.on :close do |e|
      bridge.on_gemini_close(e)
    end

    @gemini_client.on :error do |e|
      bridge.on_gemini_error(e)
    end
  end

  def safe_send(str)
    return unless @gemini_client
    begin
      @gemini_client.send(str)
    rescue => e
      @logger.error("[GeminiBridge] Error sending to Gemini: #{e.message}")
    end
  end

  def notify_browser(payload)
    return unless @browser_ws

    msg = payload.to_json
    if defined?(EventMachine) && EventMachine.reactor_running?
      EventMachine.schedule do
        begin
          @browser_ws.send(msg)
        rescue => e
          @logger.error("[GeminiBridge] Error sending to browser in EM: #{e.message}")
        end
      end
    else
      begin
        @browser_ws.send(msg)
      rescue => e
        @logger.error("[GeminiBridge] Error sending to browser: #{e.message}")
      end
    end
  end

  def start_mock_session
    @is_open = true
    @setup_completed = true
    notify_browser({ type: 'setup_complete', message: '[MOCK] 面接の準備が完了しました。' })
    Thread.new do
      sleep 0.5
      notify_browser({
        type: 'gemini_response',
        audio_chunks: [],
        text: 'それでは模擬面接を始めます。まずは簡単に自己紹介をお願いします。',
        interrupted: false,
        turn_complete: true
      })
    end
  end
end

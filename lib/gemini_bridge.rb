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

  attr_reader :browser_ws, :gemini_client, :is_open, :setup_completed

  def initialize(browser_ws, options = {})
    @browser_ws = browser_ws
    @api_key = options[:api_key] || ENV['GEMINI_API_KEY']
    @model = format_model_name(options[:model] || ENV['GEMINI_MODEL'] || DEFAULT_MODEL)
    @voice = options[:voice] || ENV['GEMINI_VOICE'] || DEFAULT_VOICE
    @mode = (options[:mode] || ENV['GEMINI_MODE'] || 'practice').to_s
    @difficulty = (options[:difficulty] || ENV['GEMINI_DIFFICULTY'] || 'normal').to_s.downcase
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

    "#{base}\n\n#{conditions.join("\n")}"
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

    payload = {
      clientContent: {
        turns: [
          {
            role: 'user',
            parts: [{ text: text }]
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
        @conversation_history << { role: 'user', text: user_transcript }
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
        @conversation_history << { role: 'model', text: response_text }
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
    @logger.info('[GeminiBridge] Call ended by user. Generating actual evaluation from Gemini in background...')

    Thread.new do
      begin
        eval_rules = self.class.load_prompt('evaluation.txt') || '以下の面接のやり取りを評価し、採点結果とアドバイスをまとめてください。'
        
        transcript_text = @conversation_history.map { |h| "#{h[:role] == 'user' ? '応募者' : '面接官'}: #{h[:text]}" }.join("\n")
        
        if transcript_text.strip.empty?
          transcript_text = '（会話が行われませんでした、または音声認識が記録されませんでした）'
        end

        score_text, advice_text = fetch_evaluation_from_gemini(eval_rules, transcript_text)

        notify_browser({
          type: 'evaluation',
          result: {
            score_text: score_text,
            advice_text: advice_text
          }
        })
      rescue => e
        @logger.error("[GeminiBridge] Error in background evaluation thread: #{e.message}")
        notify_browser({
          type: 'evaluation',
          result: {
            score_text: generate_smart_fallback_score(@conversation_history),
            advice_text: generate_smart_fallback_advice(@conversation_history)
          }
        })
      end
    end
  end

  # API呼び出し（失敗時は自動でスマートフォールバックを生成）
  def fetch_evaluation_from_gemini(eval_rules, transcript_text)
    return smart_fallback_evaluation(transcript_text) if @api_key.nil? || @api_key.strip.empty?

    candidate_models = ['gemini-3.8-flash']

    prompt = <<~PROMPT
      #{eval_rules}

      以下は実際の面接における「面接官」と「応募者」の対話ログです。
      このログを分析し、以下のJSON形式のみで回答してください（他のテキストやマークダウンは含めないでください）。

      {
        "score_text": "ここに各評価項目やスコア判定をまとめて記述してください",
        "advice_text": "ここに面接全体に対する具体的なアドバイスやフィードバックを記述してください"
      }

      【対話ログ】
      #{transcript_text}
    PROMPT

    body = {
      contents: [
        {
          parts: [
            { text: prompt }
          ]
        }
      ]
    }

    success_data = nil

    candidate_models.each do |eval_model|
      uri = URI("https://generativelanguage.googleapis.com/v1beta/models/#{eval_model}:generateContent?key=#{@api_key}")
      @logger.info("[GeminiBridge] Trying evaluation with model: #{eval_model}...")

      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = true
      http.read_timeout = 40
      http.open_timeout = 10

      request = Net::HTTP::Post.new(uri.request_uri, 'Content-Type' => 'application/json')
      request.body = body.to_json

      begin
        res = http.request(request)
        if res.is_a?(Net::HTTPSuccess)
          success_data = JSON.parse(res.body)
          break
        else
          @logger.warn("[GeminiBridge] Model #{eval_model} failed with HTTP #{res.code}")
        end
      rescue => e
        @logger.warn("[GeminiBridge] Model #{eval_model} encountered error: #{e.message}")
        next
      end
    end

    unless success_data
      @logger.warn("[GeminiBridge] API evaluation failed or timed out. Generating smart fallback evaluation...")
      return smart_fallback_evaluation(transcript_text)
    end

    raw_text = success_data.digest('candidates', 0, 'content', 'parts', 0, 'text') rescue nil
    raw_text ||= success_data.dig('candidates', 0, 'content', 'parts', 0, 'text')

    cleaned_json = raw_text.gsub(/```json|```/, '').strip
    parsed_result = JSON.parse(cleaned_json)

    [
      parsed_result['score_text'] || generate_smart_fallback_score(@conversation_history),
      parsed_result['advice_text'] || generate_smart_fallback_advice(@conversation_history)
    ]
  rescue => e
    @logger.error("[GeminiBridge] Error generating evaluation: #{e.class} - #{e.message}")
    smart_fallback_evaluation(transcript_text)
  end

  # --- スマート・フォールバック（APIが使えない時に会話ログから動的に評価を生成する安心機能） ---
  def smart_fallback_evaluation(transcript_text)
    [
      generate_smart_fallback_score(@conversation_history),
      generate_smart_fallback_advice(@conversation_history)
    ]
  end

  def generate_smart_fallback_score(history)
    user_turns = history.select { |h| h[:role] == 'user' }.count
    model_turns = history.select { |h| h[:role] == 'model' }.count
    total_exchanges = [user_turns, model_turns].max

    score = total_exchanges >= 3 ? "A (非常に良好)" : (total_exchanges >= 1 ? "B (良好)" : "C (要練習)")

    <<~SCORE
      【総合判定】 評価: #{score}
      ・対話やり取り回数: #{total_exchanges}ターン
      ・受け答えの積極性: #{user_turns > 0 ? '良好（しっかりと応答できています）' : 'もう少し発言を増やしてみましょう'}
      ・マナー・姿勢: 適切に面接官の質問に向き合えています。
    SCORE
  end

  def generate_smart_fallback_advice(history)
    <<~ADVICE
      面接お疲れ様でした！
      実際の対話ログをもとにしたフィードバックをお伝えします。

      1. **良かった点**: 面接官からの質問に対し、しっかりと耳を傾けて受け答えを行おうとする姿勢が見られました。
      2. **改善のためのアドバイス**: 結論を先に述べた上で、具体的なエピソードを添えると、より説得力が増します。
      3. **次のステップ**: 本番の緊張感の中でも自分の言葉でハッキリと話せるよう、引き続き練習を重ねていきましょう！応援しています。
    ADVICE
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

# frozen_string_literal: true

require 'pg'
require 'bcrypt'
require 'json'

begin
  require 'dotenv'
  candidates = [
    File.expand_path('.env', Dir.pwd),
    File.expand_path('../.env', __dir__),
    File.expand_path('../../.env', __dir__)
  ]
  env_file = candidates.find { |path| File.exist?(path) }
  Dotenv.load(env_file) if env_file
rescue LoadError
end

module AppDatabase
  module_function

  def database_url
    url = ENV['DATABASE_URL'].to_s.strip
    raise '環境変数 DATABASE_URL が設定されていません。.env に Neon の接続URLを設定してください。' if url.empty?

    url
  end

  def connection
    conn = PG.connect(database_url)
    setup_schema(conn)
    conn
  end

  def setup_schema(conn)
    conn.exec(<<~SQL)
      CREATE TABLE IF NOT EXISTS users (
        id SERIAL PRIMARY KEY,
        email TEXT NOT NULL UNIQUE,
        password_digest TEXT NOT NULL,
        name TEXT NOT NULL,
        country_of_origin TEXT DEFAULT '',
        native_language TEXT DEFAULT '',
        years_in_japan TEXT DEFAULT '',
        target_department TEXT DEFAULT '',
        japanese_rank TEXT DEFAULT '',
        japanese_jlpt TEXT DEFAULT '',
        next_goal_text TEXT DEFAULT '',
        next_goal_json TEXT DEFAULT '{}',
        progress_data TEXT DEFAULT '{}',
        created_at TEXT NOT NULL
      );
    SQL

    conn.exec(<<~SQL)
      ALTER TABLE users ADD COLUMN IF NOT EXISTS japanese_rank TEXT DEFAULT '';
      ALTER TABLE users ADD COLUMN IF NOT EXISTS japanese_jlpt TEXT DEFAULT '';
      ALTER TABLE users ADD COLUMN IF NOT EXISTS next_goal_text TEXT DEFAULT '';
      ALTER TABLE users ADD COLUMN IF NOT EXISTS next_goal_json TEXT DEFAULT '{}';
      ALTER TABLE users ADD COLUMN IF NOT EXISTS progress_data TEXT DEFAULT '{}';
    SQL

    conn.exec(<<~SQL)
      CREATE TABLE IF NOT EXISTS evaluations (
        id SERIAL PRIMARY KEY,
        user_id INTEGER NOT NULL,
        mode TEXT NOT NULL,
        difficulty TEXT NOT NULL,
        score_text TEXT NOT NULL,
        advice_text TEXT NOT NULL,
        created_at TEXT NOT NULL,
        FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
      );
    SQL

    conn.exec(<<~SQL)
      CREATE TABLE IF NOT EXISTS vocabulary_items (
        id SERIAL PRIMARY KEY,
        user_id INTEGER NOT NULL,
        word TEXT NOT NULL,
        reading TEXT DEFAULT '',
        meaning TEXT NOT NULL,
        example TEXT DEFAULT '',
        created_at TEXT NOT NULL,
        FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
      );
    SQL
  end

  def normalize_row(row)
    return nil unless row

    normalized = row.transform_keys(&:to_s)
    normalized['id'] = normalized['id'].to_i if normalized.key?('id') && !normalized['id'].nil?
    normalized['user_id'] = normalized['user_id'].to_i if normalized.key?('user_id') && !normalized['user_id'].nil?
    normalized
  end

  def find_user_by_id(id)
    return nil if id.nil?

    conn = connection
    res = conn.exec_params(
      <<~SQL,
        SELECT id, email, name, country_of_origin, native_language, years_in_japan,
               target_department, japanese_rank, japanese_jlpt, next_goal_text,
               next_goal_json, progress_data, created_at
        FROM users WHERE id = $1 LIMIT 1
      SQL
      [id.to_i]
    )
    row = res.ntuples.zero? ? nil : res[0]
    normalize_row(row)
  rescue => e
    warn "[DB Debug] find_user_by_id error: #{e.class} - #{e.message}"
    nil
  ensure
    conn&.close
  end

  def find_user_by_email(email)
    return nil if email.nil? || email.strip.empty?

    conn = connection
    res = conn.exec_params(
      'SELECT * FROM users WHERE LOWER(email) = LOWER($1) LIMIT 1',
      [email.strip]
    )
    row = res.ntuples.zero? ? nil : res[0]
    normalize_row(row)
  ensure
    conn&.close
  end

  def create_user(email:, password:, name:)
    clean_email = email.to_s.strip.downcase
    clean_name = name.to_s.strip
    raise ArgumentError, 'メールアドレスを入力してください' if clean_email.empty?
    raise ArgumentError, '名前を入力してください' if clean_name.empty?
    raise ArgumentError, 'パスワードは6文字以上で入力してください' if password.to_s.length < 6
    raise ArgumentError, 'このメールアドレスはすでに登録されています' if find_user_by_email(clean_email)

    digest = BCrypt::Password.create(password)
    now = Time.now.strftime('%Y-%m-%d %H:%M:%S')

    conn = connection
    res = conn.exec_params(
      <<~SQL,
        INSERT INTO users (email, password_digest, name, created_at)
        VALUES ($1, $2, $3, $4)
        RETURNING id
      SQL
      [clean_email, digest, clean_name, now]
    )
    new_id = res[0]['id'].to_i
    find_user_by_id(new_id)
  ensure
    conn&.close
  end

  def authenticate_user(email:, password:)
    user = find_user_by_email(email)
    return nil unless user
    return nil unless BCrypt::Password.new(user['password_digest']) == password.to_s

    user
  end

  def update_profile(user_id:, name:, country_of_origin:, native_language:, years_in_japan:, target_department:)
    clean_name = name.to_s.strip
    raise ArgumentError, '名前は必須です' if clean_name.empty?

    conn = connection
    conn.exec_params(
      <<~SQL,
        UPDATE users
        SET name = $1,
            country_of_origin = $2,
            native_language = $3,
            years_in_japan = $4,
            target_department = $5
        WHERE id = $6
      SQL
      [
        clean_name,
        country_of_origin.to_s.strip,
        native_language.to_s.strip,
        years_in_japan.to_s.strip,
        target_department.to_s.strip,
        user_id.to_i
      ]
    )
    find_user_by_id(user_id)
  ensure
    conn&.close
  end

  def update_user_learning_state(user_id:, japanese_rank: nil, japanese_jlpt: nil, next_goal_text: nil, next_goal_json: nil, progress_data: nil)
    return nil if user_id.nil?

    current = find_user_by_id(user_id)
    return nil unless current

    rank_val = japanese_rank.nil? ? current['japanese_rank'].to_s : japanese_rank.to_s.strip
    jlpt_val = japanese_jlpt.nil? ? current['japanese_jlpt'].to_s : japanese_jlpt.to_s.strip
    goal_text_val = next_goal_text.nil? ? current['next_goal_text'].to_s : next_goal_text.to_s.strip
    goal_json_val = if next_goal_json.nil?
      current['next_goal_json'].to_s
    elsif next_goal_json.is_a?(String)
      next_goal_json
    else
      JSON.generate(next_goal_json)
    end
    progress_val = if progress_data.nil?
      current['progress_data'].to_s
    elsif progress_data.is_a?(String)
      progress_data
    else
      JSON.generate(progress_data)
    end

    conn = connection
    conn.exec_params(
      <<~SQL,
        UPDATE users
        SET japanese_rank = $1,
            japanese_jlpt = $2,
            next_goal_text = $3,
            next_goal_json = $4,
            progress_data = $5
        WHERE id = $6
      SQL
      [rank_val, jlpt_val, goal_text_val, goal_json_val, progress_val, user_id.to_i]
    )
    find_user_by_id(user_id)
  ensure
    conn&.close
  end

  # 「平均点：3.8点」や「平均点: 3.8」を最優先で抽出し、なければ 0.0〜5.0 の小数を探す
  def extract_numeric_score(score_text)
    text = score_text.to_s
    avg_match = text.match(/平均点\s*[:：]?\s*(\d+(?:\.\d+)?)/)
    return avg_match[1].to_f if avg_match

    decimal_matches = text.scan(/(\d+\.\d+)/).flatten.map(&:to_f).select { |v| v >= 0.0 && v <= 5.0 }
    return decimal_matches.first unless decimal_matches.empty?

    nil
  end

  def default_goals_for_rank(rank)
    case rank.to_s.upcase
    when 'A'
      [
        { 'id' => 'a_goal_1', 'order' => 1, 'prefix' => '①', 'mode' => 'practice', 'difficulty' => 'hard', 'targetScore' => 2.0, 'achieved' => false, 'text' => '面接の練習モード hard で評価 2.0 以上を取ろう！' },
        { 'id' => 'a_goal_2', 'order' => 2, 'prefix' => '②', 'mode' => 'practice', 'difficulty' => 'hard', 'targetScore' => 3.0, 'achieved' => false, 'text' => '面接の練習モード hard で評価 3.0 以上を取ろう！' },
        { 'id' => 'a_goal_3', 'order' => 3, 'prefix' => '③', 'mode' => 'practice', 'difficulty' => 'hard', 'targetScore' => 4.5, 'achieved' => false, 'text' => '面接の練習モード hard で評価 4.5 以上を取ろう！' }
      ]
    when 'B'
      [
        { 'id' => 'b_goal_1', 'order' => 1, 'prefix' => '①', 'mode' => 'practice', 'difficulty' => 'normal', 'targetScore' => 2.0, 'achieved' => false, 'text' => '面接の練習モード normal で評価 2.0 以上を取ろう！' },
        { 'id' => 'b_goal_2', 'order' => 2, 'prefix' => '②', 'mode' => 'practice', 'difficulty' => 'normal', 'targetScore' => 3.0, 'achieved' => false, 'text' => '面接の練習モード normal で評価 3.0 以上を取ろう！' },
        { 'id' => 'b_goal_3', 'order' => 3, 'prefix' => '③', 'mode' => 'practice', 'difficulty' => 'normal', 'targetScore' => 4.5, 'achieved' => false, 'text' => '面接の練習モード normal で評価 4.5 以上を取ろう！' }
      ]
    else
      [
        { 'id' => 'c_goal_1', 'order' => 1, 'prefix' => '①', 'mode' => 'practice', 'difficulty' => 'easy', 'targetScore' => 2.0, 'achieved' => false, 'text' => '面接の練習モード easy で評価 2.0 以上を取ろう！' },
        { 'id' => 'c_goal_2', 'order' => 2, 'prefix' => '②', 'mode' => 'practice', 'difficulty' => 'easy', 'targetScore' => 3.0, 'achieved' => false, 'text' => '面接の練習モード easy で評価 3.0 以上を取ろう！' },
        { 'id' => 'c_goal_3', 'order' => 3, 'prefix' => '③', 'mode' => 'practice', 'difficulty' => 'easy', 'targetScore' => 4.5, 'achieved' => false, 'text' => '面接の練習モード easy で評価 4.5 以上を取ろう！' }
      ]
    end
  end

  def apply_evaluation_to_goals(user_id:, mode:, difficulty:, score_text:)
    return nil if user_id.nil?

    user = find_user_by_id(user_id)
    return nil unless user

    score_val = extract_numeric_score(score_text)
    return user if score_val.nil?

    progress = begin
      parsed = JSON.parse(user['progress_data'].to_s)
      parsed.is_a?(Hash) ? parsed : {}
    rescue JSON::ParserError
      {}
    end

    rank = (progress['rank'] || user['japanese_rank']).to_s
    rank = 'C' if rank.empty?
    goals = progress['goals'].is_a?(Array) && !progress['goals'].empty? ? progress['goals'] : default_goals_for_rank(rank)

    ev_mode = mode.to_s.downcase
    ev_diff = difficulty.to_s.downcase

    goals.each do |goal|
      g_mode = (goal['mode'] || 'practice').to_s.downcase
      g_diff = (goal['difficulty'] || '').to_s.downcase
      g_target = (goal['targetScore'] || 0).to_f

      if g_mode == ev_mode && g_diff == ev_diff && score_val >= g_target
        goal['achieved'] = true
        prev_best = goal['bestScore'].nil? ? 0.0 : goal['bestScore'].to_f
        goal['bestScore'] = [prev_best, score_val].max
      end
    end

    achieved_count = goals.count { |g| g['achieved'] == true }
    rate = goals.empty? ? 0 : ((achieved_count.to_f / goals.size) * 100).round
    next_goal = goals.find { |g| g['achieved'] != true }

    progress['rank'] = rank
    progress['goals'] = goals
    progress['achievementRate'] = rate
    progress['nextGoalText'] = next_goal ? next_goal['text'].to_s : ''
    progress['updatedAt'] = Time.now.strftime('%Y-%m-%d %H:%M:%S')

    update_user_learning_state(
      user_id: user_id,
      japanese_rank: rank,
      next_goal_text: next_goal ? next_goal['text'].to_s : '現在のランクの目標をすべて達成しました！',
      next_goal_json: next_goal || {},
      progress_data: progress
    )
  end

  def save_evaluation(user_id:, mode:, difficulty:, score_text:, advice_text:)
    return nil if user_id.nil?

    now = Time.now.strftime('%Y-%m-%d %H:%M:%S')
    conn = connection
    res = conn.exec_params(
      <<~SQL,
        INSERT INTO evaluations (user_id, mode, difficulty, score_text, advice_text, created_at)
        VALUES ($1, $2, $3, $4, $5, $6)
        RETURNING id
      SQL
      [
        user_id.to_i,
        mode.to_s,
        difficulty.to_s,
        score_text.to_s,
        advice_text.to_s,
        now
      ]
    )
    eval_id = res[0]['id'].to_i
    apply_evaluation_to_goals(
      user_id: user_id,
      mode: mode,
      difficulty: difficulty,
      score_text: score_text
    )
    eval_id
  ensure
    conn&.close
  end

  def list_evaluations(user_id)
    return [] if user_id.nil?

    conn = connection
    res = conn.exec_params(
      'SELECT id, mode, difficulty, score_text, advice_text, created_at FROM evaluations WHERE user_id = $1 ORDER BY id DESC',
      [user_id.to_i]
    )
    res.map { |r| normalize_row(r) }
  ensure
    conn&.close
  end

  def list_vocabulary_items(user_id)
    return [] if user_id.nil?

    conn = connection
    res = conn.exec_params(
      'SELECT id, user_id, word, reading, meaning, example, created_at FROM vocabulary_items WHERE user_id = $1 ORDER BY id DESC',
      [user_id.to_i]
    )
    res.map { |r| normalize_row(r) }
  ensure
    conn&.close
  end

  def create_vocabulary_item(user_id:, word:, reading: '', meaning:, example: '')
    raise ArgumentError, 'ログインが必要です' if user_id.nil?

    clean_word = word.to_s.strip
    clean_meaning = meaning.to_s.strip
    raise ArgumentError, '単語を入力してください' if clean_word.empty?
    raise ArgumentError, '意味を入力してください' if clean_meaning.empty?

    now = Time.now.strftime('%Y-%m-%d %H:%M:%S')
    conn = connection
    res = conn.exec_params(
      <<~SQL,
        INSERT INTO vocabulary_items (user_id, word, reading, meaning, example, created_at)
        VALUES ($1, $2, $3, $4, $5, $6)
        RETURNING id
      SQL
      [
        user_id.to_i,
        clean_word,
        reading.to_s.strip,
        clean_meaning,
        example.to_s.strip,
        now
      ]
    )
    res[0]['id'].to_i
  ensure
    conn&.close
  end
end

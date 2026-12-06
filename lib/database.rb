# frozen_string_literal: true

require 'sqlite3'
require 'bcrypt'
require 'fileutils'

module AppDatabase
  DB_PATH = ENV.fetch('DATABASE_PATH', File.expand_path('../db/interview_app.db', __dir__))

  module_function

  def connection
    FileUtils.mkdir_p(File.dirname(DB_PATH))
    db = SQLite3::Database.new(DB_PATH)
    db.results_as_hash = true
    db.execute('PRAGMA foreign_keys = ON;')
    setup_schema(db)
    db
  end

  def setup_schema(db)
    db.execute(<<~SQL)
      CREATE TABLE IF NOT EXISTS users (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        email TEXT NOT NULL UNIQUE,
        password_digest TEXT NOT NULL,
        name TEXT NOT NULL,
        country_of_origin TEXT DEFAULT '',
        native_language TEXT DEFAULT '',
        years_in_japan TEXT DEFAULT '',
        target_department TEXT DEFAULT '',
        created_at TEXT NOT NULL
      );
    SQL

    db.execute(<<~SQL)
      CREATE TABLE IF NOT EXISTS evaluations (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        user_id INTEGER NOT NULL,
        mode TEXT NOT NULL,
        difficulty TEXT NOT NULL,
        score_text TEXT NOT NULL,
        advice_text TEXT NOT NULL,
        created_at TEXT NOT NULL,
        FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
      );
    SQL
  end

  def normalize_row(row)
    return nil unless row
    row.transform_keys(&:to_s)
  end

  def find_user_by_id(id)
    return nil if id.nil?
    db = connection
    puts "[DB Debug] DB_PATH=#{DB_PATH} searching id=#{id.inspect} (to_i=#{id.to_i})"
    row = db.get_first_row(
      'SELECT id, email, name, country_of_origin, native_language, years_in_japan, target_department, created_at FROM users WHERE id = ?',
      [id.to_i]
    )
    puts "[DB Debug] row=#{row.inspect}"
    normalize_row(row)
  rescue => e
    warn "[DB Debug] find_user_by_id error: #{e.class} - #{e.message}"
    nil
  ensure
    db&.close
  end

  def find_user_by_email(email)
    return nil if email.nil? || email.strip.empty?
    db = connection
    row = db.get_first_row('SELECT * FROM users WHERE LOWER(email) = LOWER(?)', [email.strip])
    normalize_row(row)
  ensure
    db&.close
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

    db = connection
    db.execute(
      <<~SQL,
        INSERT INTO users (email, password_digest, name, created_at)
        VALUES (?, ?, ?, ?)
      SQL
      [clean_email, digest, clean_name, now]
    )
    find_user_by_id(db.last_insert_row_id)
  ensure
    db&.close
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

    db = connection
    db.execute(
      <<~SQL,
        UPDATE users
        SET name = ?,
            country_of_origin = ?,
            native_language = ?,
            years_in_japan = ?,
            target_department = ?
        WHERE id = ?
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
    db&.close
  end

  def save_evaluation(user_id:, mode:, difficulty:, score_text:, advice_text:)
    return nil if user_id.nil?

    now = Time.now.strftime('%Y-%m-%d %H:%M:%S')
    db = connection
    db.execute(
      <<~SQL,
        INSERT INTO evaluations (user_id, mode, difficulty, score_text, advice_text, created_at)
        VALUES (?, ?, ?, ?, ?, ?)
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
    db.last_insert_row_id
  ensure
    db&.close
  end

  def list_evaluations(user_id)
    return [] if user_id.nil?
    db = connection
    rows = db.execute(
      'SELECT id, mode, difficulty, score_text, advice_text, created_at FROM evaluations WHERE user_id = ? ORDER BY id DESC',
      [user_id.to_i]
    )
    rows.map { |r| normalize_row(r) }
  ensure
    db&.close
  end
end
source 'https://rubygems.org'

gem 'rails', '~> 8.1.4'
# Use sqlite3 as the database for Active Record
gem 'sqlite3', '~> 2.10'
gem 'mysql2', '~> 0.5'
# Use Puma as the app server
gem 'puma', '~> 8.0'
# Build JSON APIs with ease. Read more: https://github.com/rails/jbuilder
gem 'jbuilder', '~> 2.15'
# Use Redis adapter to run Action Cable in production
gem 'redis', '~> 6.0'
# Use ActiveModel has_secure_password
gem 'bcrypt', '~> 3.1', '>= 3.1.22'
# Verifies the ID tokens issued by the OpenID Connect provider
gem 'jwt', '~> 3.0'
# Carries the requests to the OpenID Connect provider. From 0.10 on the
# library bounds the response header and every line it reads before the body.
gem 'net-http', '>= 0.10'

gem 'tzinfo-data', '~> 1.2026'

# Use Capistrano for deployment
gem 'capistrano', '~> 3.20'
gem 'capistrano-rails', '~> 1.7'
gem 'capistrano-rbenv', '~> 2.2'

gem 'kaminari', '~> 1.3'
# elasticsearch-model 8.0.1 caps the client at 8.x; the 8.x client is
# wire-compatible with the deployed Elasticsearch 9.5.0 server.
gem 'elasticsearch', '~> 8.19'
gem 'elasticsearch-model', '~> 8.0'
gem 'faraday', '~> 2.15'

gem 'carrierwave', '~> 3.1', '>= 3.1.4'
gem 'mini_magick', '~> 5.4'

gem 'redcarpet', '~> 3.6', '>= 3.6.1'

gem 'apipie-rails', '~> 1.5', '>= 1.5.1'

group :development, :test do
  gem 'debug', platforms: :mri
end

group :development do
  gem 'listen', '~> 3.10'
  # Spring speeds up development by keeping your application running in the background. Read more: https://github.com/rails/spring
  gem 'spring', '~> 4.7'
  gem 'spring-watcher-listen', '~> 2.1'
end

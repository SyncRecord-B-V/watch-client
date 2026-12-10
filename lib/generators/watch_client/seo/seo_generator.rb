# frozen_string_literal: true

require 'rails/generators/base'
require 'rails/generators/active_record'

module WatchClient
  module Generators
    # bin/rails generate watch_client:seo
    # A table for the Autonomous SEO configuration shared by all of the app's servers (config.seo_store =
    # :active_record). Only needed with more than one server; the default file store needs nothing.
    class SeoGenerator < Rails::Generators::Base
      include Rails::Generators::Migration

      source_root File.expand_path('templates', __dir__)
      desc 'Creates a migration for the watch_seo_snapshots table (config.seo_store = :active_record)'

      def self.next_migration_number(dirname)
        ActiveRecord::Generators::Base.next_migration_number(dirname)
      end

      def copy_migration
        migration_template 'create_watch_seo_snapshots.rb.tt', 'db/migrate/create_watch_seo_snapshots.rb'
      end

      # Used by the template (rendered with this generator's binding).
      def migration_version
        "[#{ActiveRecord::VERSION::MAJOR}.#{ActiveRecord::VERSION::MINOR}]"
      end

      def show_next_steps
        say ''
        say 'Next steps:', :green
        say '  1. bin/rails db:migrate'
        say '  2. In config/initializers/watch_client.rb: c.seo_store = :active_record'
        say '  3. Use <%= watch_seo_tags ... %> in the layout instead of your own title/description tags'
      end
    end
  end
end

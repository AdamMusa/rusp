# Alternative constant names for Rusp's classes, so model code can say
# `class ApplicationRecord < ActiveRecord::Base`,
# `rescue ActiveRecord::RecordNotFound`, `class CreatePosts <
# ActiveRecord::Migration` (a version tag such as `[8.0]` is accepted and ignored),
# `ActiveModel::Validator`. Plain constant aliases: nothing is defined at
# run time. (ActiveRecord::Relation and the data layer's errors are
# defined under those names: relation.rb, errors.rb, adapters/sqlite.rb.)
module ActiveRecord
  Base = Rusp::Record
  Migration = Rusp::Migration
  Schema = Rusp::Schema
  IrreversibleMigration = Rusp::IrreversibleMigration
  Result = Rusp::Result
  ConnectionAdapters = Rusp::DatabaseConnection
  ActiveRecordError = Rusp::Error
  ConstraintError = Rusp::ConstraintError
  UnknownAttributeError = Rusp::UnknownAttributeError
  ConnectionNotEstablished = Rusp::ConnectionNotEstablished
  NoDatabaseError = Rusp::NoDatabaseError
  Deadlocked = Rusp::Deadlocked
  LockWaitTimeout = Rusp::LockWaitTimeout
  SerializationFailure = Rusp::SerializationFailure
  ValueTooLong = Rusp::ValueTooLong
  RangeError = Rusp::ValueOutOfRange
  QueryCanceled = Rusp::QueryCanceled

  module Type
    Value = Rusp::Type::Value

    def self.register(name, klass, **_o)
      Rusp::Type.register(name, klass)
    end

    def self.lookup(name, **_o)
      Rusp::Type.lookup(name)
    end
  end
end

module ActiveModel
  Errors = Rusp::Errors
  Error = Rusp::ErrorEntry
  Validator = Rusp::RecordValidator
  EachValidator = Rusp::EachValidator
  ValidationError = Rusp::RecordInvalid
  Name = Rusp::ModelName

  module Type
    Value = Rusp::Type::Value
  end
end

module ActiveSupport
  module MessageVerifier
    InvalidSignature = Rusp::InvalidSignature
  end
end

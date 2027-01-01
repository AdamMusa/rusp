# Alternative constant names for Rusp's classes, so model code can say
# `class ApplicationRecord < ActiveRecord::Base`,
# `rescue ActiveRecord::RecordNotFound`, `class CreatePosts <
# ActiveRecord::Migration` (a version tag such as `[8.0]` is accepted and ignored),
# `ActiveModel::Validator`. Plain constant aliases: nothing is defined at
# run time.
module ActiveRecord
  Base = Rusp::Record
  Relation = Rusp::Relation
  Migration = Rusp::Migration
  Schema = Rusp::Schema
  IrreversibleMigration = Rusp::IrreversibleMigration
  Result = Rusp::Result
  ConnectionAdapters = Rusp::DatabaseConnection
  Rollback = Rusp::Rollback
  ActiveRecordError = Rusp::Error
  RecordNotFound = Rusp::RecordNotFound
  RecordInvalid = Rusp::RecordInvalid
  RecordNotSaved = Rusp::RecordNotSaved
  RecordNotDestroyed = Rusp::RecordNotDestroyed
  RecordNotUnique = Rusp::RecordNotUnique
  NotNullViolation = Rusp::NotNullViolation
  InvalidForeignKey = Rusp::InvalidForeignKey
  CheckViolation = Rusp::CheckViolation
  StatementInvalid = Rusp::SQLiteError
  ConstraintError = Rusp::ConstraintError
  StaleObjectError = Rusp::StaleObjectError
  ReadOnlyRecord = Rusp::ReadOnlyRecord
  ReadonlyAttributeError = Rusp::ReadonlyAttributeError
  StrictLoadingViolationError = Rusp::StrictLoadingViolationError
  AssociationTypeMismatch = Rusp::AssociationTypeMismatch
  DeleteRestrictionError = Rusp::DeleteRestrictionError
  SoleRecordExceeded = Rusp::SoleRecordExceeded
  UnknownAttributeError = Rusp::UnknownAttributeError
  UnknownAttributeReference = Rusp::UnknownAttributeReference
  PreparedStatementInvalid = Rusp::PreparedStatementInvalid
  ConfigurationError = Rusp::ConfigurationError
  ConnectionNotEstablished = Rusp::ConnectionNotEstablished
  NoDatabaseError = Rusp::NoDatabaseError
  Deadlocked = Rusp::Deadlocked
  LockWaitTimeout = Rusp::LockWaitTimeout
  SerializationFailure = Rusp::SerializationFailure
  ValueTooLong = Rusp::ValueTooLong
  RangeError = Rusp::ValueOutOfRange
  QueryCanceled = Rusp::QueryCanceled

  module NestedAttributes
    TooManyRecords = Rusp::TooManyRecords
  end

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
  StrictValidationFailed = Rusp::StrictValidationFailed
  UnknownAttributeError = Rusp::UnknownAttributeError
  ValidationError = Rusp::RecordInvalid
  Name = Rusp::ModelName

  # ActiveModel::Type::Boolean.new.cast(params[:draft]), cast as a form's boolean:
  # "0", "f", "false", "off" (upper or lower case), false and 0 are false;
  # "" and nil are nil; anything else is true.
  module Type
    Value = Rusp::Type::Value

    class Boolean < Rusp::Type::Value
      FALSE_VALUES = ["0", "f", "F", "false", "FALSE", "off", "OFF"]

      def type; :boolean; end

      def cast(value)
        return nil if value.nil? || value == ""
        return false if value == false || value == 0
        !FALSE_VALUES.include?(value.to_s)
      end
    end
  end
end

module ActiveRecord
  module Type
    Boolean = ActiveModel::Type::Boolean
  end
end

module ActiveSupport
  module MessageVerifier
    InvalidSignature = Rusp::InvalidSignature
  end
end

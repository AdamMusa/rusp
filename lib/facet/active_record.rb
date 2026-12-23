# Active Record's names for Facet's classes, so Rails code reads as it
# was written: `class ApplicationRecord < ActiveRecord::Base`,
# `rescue ActiveRecord::RecordNotFound`, `class CreatePosts <
# ActiveRecord::Migration[8.0]` (facet build drops the [8.0]),
# `ActiveModel::Validator`. Plain constant aliases: nothing is defined at
# run time.
module ActiveRecord
  Base = Facet::Record
  Relation = Facet::Relation
  Migration = Facet::Migration
  Schema = Facet::Schema
  IrreversibleMigration = Facet::IrreversibleMigration
  Result = Facet::Result
  ConnectionAdapters = Facet::DatabaseConnection
  Rollback = Facet::Rollback
  ActiveRecordError = Facet::Error
  RecordNotFound = Facet::RecordNotFound
  RecordInvalid = Facet::RecordInvalid
  RecordNotSaved = Facet::RecordNotSaved
  RecordNotDestroyed = Facet::RecordNotDestroyed
  RecordNotUnique = Facet::RecordNotUnique
  NotNullViolation = Facet::NotNullViolation
  InvalidForeignKey = Facet::InvalidForeignKey
  CheckViolation = Facet::CheckViolation
  StatementInvalid = Facet::SQLiteError
  ConstraintError = Facet::ConstraintError
  StaleObjectError = Facet::StaleObjectError
  ReadOnlyRecord = Facet::ReadOnlyRecord
  ReadonlyAttributeError = Facet::ReadonlyAttributeError
  StrictLoadingViolationError = Facet::StrictLoadingViolationError
  AssociationTypeMismatch = Facet::AssociationTypeMismatch
  DeleteRestrictionError = Facet::DeleteRestrictionError
  SoleRecordExceeded = Facet::SoleRecordExceeded
  UnknownAttributeError = Facet::UnknownAttributeError
  UnknownAttributeReference = Facet::UnknownAttributeReference
  PreparedStatementInvalid = Facet::PreparedStatementInvalid
  ConfigurationError = Facet::ConfigurationError
  ConnectionNotEstablished = Facet::ConnectionNotEstablished
  NoDatabaseError = Facet::NoDatabaseError
  Deadlocked = Facet::Deadlocked
  LockWaitTimeout = Facet::LockWaitTimeout
  SerializationFailure = Facet::SerializationFailure
  ValueTooLong = Facet::ValueTooLong
  RangeError = Facet::ValueOutOfRange
  QueryCanceled = Facet::QueryCanceled

  module NestedAttributes
    TooManyRecords = Facet::TooManyRecords
  end

  module Type
    Value = Facet::Type::Value

    def self.register(name, klass, **_o)
      Facet::Type.register(name, klass)
    end

    def self.lookup(name, **_o)
      Facet::Type.lookup(name)
    end
  end
end

module ActiveModel
  Errors = Facet::Errors
  Error = Facet::ErrorEntry
  Validator = Facet::RecordValidator
  EachValidator = Facet::EachValidator
  StrictValidationFailed = Facet::StrictValidationFailed
  UnknownAttributeError = Facet::UnknownAttributeError
  ValidationError = Facet::RecordInvalid
  Name = Facet::ModelName

  module Type
    Value = Facet::Type::Value
  end
end

module ActiveSupport
  module MessageVerifier
    InvalidSignature = Facet::InvalidSignature
  end
end

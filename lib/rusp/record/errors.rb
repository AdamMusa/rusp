# The data layer's exceptions (rusp/active_record aliases each one, e.g.
# ActiveRecord::RecordNotFound is Rusp::RecordNotFound).
#
#   Rusp::RecordNotFound            ActiveRecord::RecordNotFound (a 404 when it escapes a controller)
#   Rusp::RecordInvalid             save!/create! on an invalid record (#record)
#   Rusp::RecordNotSaved            save! halted by a callback (#record)
#   Rusp::RecordNotDestroyed        destroy! halted (#record)
#   Rusp::RecordNotUnique           a UNIQUE / PRIMARY KEY violation (a Rusp::ConstraintError)
#   Rusp::NotNullViolation, InvalidForeignKey, CheckViolation   the other constraint violations
#   Rusp::StaleObjectError          optimistic locking (lock_version)
#   Rusp::ReadOnlyRecord            saving or destroying a readonly record
#   Rusp::StrictLoadingViolationError   lazy-loading an association of a strict_loading record
#   Rusp::AssociationTypeMismatch   assigning a record of the wrong class to an association
#   Rusp::DeleteRestrictionError    dependent: :restrict_with_exception
#   Rusp::SoleRecordExceeded        sole / find_sole_by found more than one
#   Rusp::UnknownAttributeError     assigning an attribute the model does not have
#   Rusp::TooManyRecords            accepts_nested_attributes_for ..., limit:
#   Rusp::StrictValidationFailed    a `strict: true` validation
# The data layer's errors are defined as ActiveRecord::RecordInvalid,
# ActiveModel::UnknownAttributeError and the like, the names error pages,
# logs, the console and `e.class.name` show; Rusp's names are the same
# classes.
module ActiveRecord
  class RecordNotSaved < Rusp::Error
    attr_reader :record
    def initialize(msg = "Failed to save the record", record = nil)
      super(msg)
      @record = record
    end
  end

  class RecordNotDestroyed < Rusp::Error
    attr_reader :record
    def initialize(msg = "Failed to destroy the record", record = nil)
      super(msg)
      @record = record
    end
  end

  # Raised by an update or destroy of a record whose lock_version moved on.
  class StaleObjectError < Rusp::Error
    attr_reader :record, :attempted_action
    def initialize(msg = "Attempted to update a stale object", record = nil, attempted_action = "update")
      super(msg)
      @record = record
      @attempted_action = attempted_action
    end
  end

  # Raise inside a transaction block to roll it back silently.
  class Rollback < Rusp::Error; end

  class RecordInvalid < Rusp::Error
    attr_reader :record
    def initialize(record)
      @record = record
      super("Validation failed: " + record.errors.full_messages.join(", "))
    end
  end

  class ReadOnlyRecord < Rusp::Error; end
  class StrictLoadingViolationError < Rusp::Error; end
  class AssociationTypeMismatch < Rusp::Error; end
  class DeleteRestrictionError < Rusp::Error; end
  class SoleRecordExceeded < Rusp::Error; end
  class UnknownAttributeReference < Rusp::Error; end
  class PreparedStatementInvalid < Rusp::Error; end
  class ReadonlyAttributeError < Rusp::Error; end
  class ConfigurationError < Rusp::Error; end

  module NestedAttributes
    class TooManyRecords < Rusp::Error; end
  end
end

module ActiveModel
  class StrictValidationFailed < Rusp::Error; end
  class UnknownAttributeError < Rusp::Error; end
end

module Rusp
  RecordNotSaved = ::ActiveRecord::RecordNotSaved
  RecordNotDestroyed = ::ActiveRecord::RecordNotDestroyed
  StaleObjectError = ::ActiveRecord::StaleObjectError
  Rollback = ::ActiveRecord::Rollback
  RecordInvalid = ::ActiveRecord::RecordInvalid
  ReadOnlyRecord = ::ActiveRecord::ReadOnlyRecord
  StrictLoadingViolationError = ::ActiveRecord::StrictLoadingViolationError
  AssociationTypeMismatch = ::ActiveRecord::AssociationTypeMismatch
  DeleteRestrictionError = ::ActiveRecord::DeleteRestrictionError
  SoleRecordExceeded = ::ActiveRecord::SoleRecordExceeded
  TooManyRecords = ::ActiveRecord::NestedAttributes::TooManyRecords
  StrictValidationFailed = ::ActiveModel::StrictValidationFailed
  UnknownAttributeError = ::ActiveModel::UnknownAttributeError
  UnknownAttributeReference = ::ActiveRecord::UnknownAttributeReference
  PreparedStatementInvalid = ::ActiveRecord::PreparedStatementInvalid
  ReadonlyAttributeError = ::ActiveRecord::ReadonlyAttributeError
  ConfigurationError = ::ActiveRecord::ConfigurationError
  class InvalidSignature < Error; end
  class NotSupported < Error; end
end

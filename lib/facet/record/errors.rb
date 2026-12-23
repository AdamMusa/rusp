# The data layer's exceptions, named as Active Record names them (the
# ActiveRecord::* constants in facet/active_record are aliases of these).
#
#   Facet::RecordNotFound            ActiveRecord::RecordNotFound (a 404 when it escapes a controller)
#   Facet::RecordInvalid             save!/create! on an invalid record (#record)
#   Facet::RecordNotSaved            save! halted by a callback (#record)
#   Facet::RecordNotDestroyed        destroy! halted (#record)
#   Facet::RecordNotUnique           a UNIQUE / PRIMARY KEY violation (a Facet::ConstraintError)
#   Facet::NotNullViolation, InvalidForeignKey, CheckViolation   the other constraint violations
#   Facet::StaleObjectError          optimistic locking (lock_version)
#   Facet::ReadOnlyRecord            saving or destroying a readonly record
#   Facet::StrictLoadingViolationError   lazy-loading an association of a strict_loading record
#   Facet::AssociationTypeMismatch   assigning a record of the wrong class to an association
#   Facet::DeleteRestrictionError    dependent: :restrict_with_exception
#   Facet::SoleRecordExceeded        sole / find_sole_by found more than one
#   Facet::UnknownAttributeError     assigning an attribute the model does not have
#   Facet::TooManyRecords            accepts_nested_attributes_for ..., limit:
#   Facet::StrictValidationFailed    a `strict: true` validation
module Facet
  class RecordNotSaved < Error
    attr_reader :record
    def initialize(msg = "Failed to save the record", record = nil)
      super(msg)
      @record = record
    end
  end

  class RecordNotDestroyed < Error
    attr_reader :record
    def initialize(msg = "Failed to destroy the record", record = nil)
      super(msg)
      @record = record
    end
  end

  # Raised by an update or destroy of a record whose lock_version moved on.
  class StaleObjectError < Error
    attr_reader :record, :attempted_action
    def initialize(msg = "Attempted to update a stale object", record = nil, attempted_action = "update")
      super(msg)
      @record = record
      @attempted_action = attempted_action
    end
  end

  # Raise inside a transaction block to roll it back silently.
  class Rollback < Error; end

  class RecordInvalid < Error
    attr_reader :record
    def initialize(record)
      @record = record
      super("Validation failed: " + record.errors.full_messages.join(", "))
    end
  end

  class ReadOnlyRecord < Error; end
  class StrictLoadingViolationError < Error; end
  class AssociationTypeMismatch < Error; end
  class DeleteRestrictionError < Error; end
  class SoleRecordExceeded < Error; end
  class TooManyRecords < Error; end
  class StrictValidationFailed < Error; end
  class UnknownAttributeError < Error; end
  class UnknownAttributeReference < Error; end
  class PreparedStatementInvalid < Error; end
  class ReadonlyAttributeError < Error; end
  class InvalidSignature < Error; end
  class ConfigurationError < Error; end
  class NotSupported < Error; end
end

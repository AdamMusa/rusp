# Conflicts: what a replayed write gets when the record changed meanwhile
# (loaded with Rusp.offline in apps that have models; docs/offline.md#conflicts).
#
# Two preconditions, both checked by the server:
#
# * lock_version (optimistic locking): a model with a `lock_version`
#   column refuses an update or destroy whose lock_version (the form's
#   hidden field, a JSON client's attribute) is not the row's, raising
#   Rusp::StaleObjectError. ApplicationController answers it as a conflict:
#
#     rescue_from Rusp::StaleObjectError, with: :render_offline_conflict
#
# * updated_at, for models without lock_version: the client sends the
#   `updated_at` it last saw as `_updated_at`, and the action asks first:
#
#     def update
#       return if offline_conflict?(@post)
#       ...
#
# Either way the answer is a 409 with the record as it is now:
# {"error": "conflict", "message": ..., "record": {...}} for JSON clients and
# replays (the outbox), a short HTML page otherwise. offline_fields(record)
# writes the hidden fields a form needs for both.
module Rusp
  class Controller
    # rescue_from Rusp::StaleObjectError, with: :render_offline_conflict
    def render_offline_conflict(error)
      rec = error.is_a?(StaleObjectError) ? error.record : nil
      current = nil
      unless rec.nil?
        begin
          current = rec.reload
        rescue RecordNotFound
          current = nil
        end
      end
      what = error.is_a?(StaleObjectError) ? error.attempted_action.to_s : "update"
      offline_conflict_response(current, "The record was changed by someone else; your #{what} was not applied.")
    end

    # true (and the 409 rendered) when the request's `_updated_at` is not
    # the record's updated_at; false when it matches or was not sent.
    def offline_conflict?(record)
      given = params["_updated_at"].to_s
      return false if given.empty?
      return false if Offline.same_time?(given, record.read_attribute("updated_at").to_s)
      offline_conflict_response(record, "The record was changed by someone else; your change was not applied.")
      true
    end

    # The 409 itself: JSON for replays and JSON clients, HTML otherwise.
    def offline_conflict_response(record, message)
      if !request["x-rusp-replay"].nil? || request.wants_json?
        render json: { "error" => "conflict", "message" => message, "status" => 409,
                       "record" => (record.nil? ? nil : record.as_json) }, status: 409
      else
        render html: "<!doctype html><meta charset=\"utf-8\"><title>Changed elsewhere</title>" \
                     "<h1>Changed elsewhere</h1><p>#{Rusp.escape_html(message)}</p>" \
                     "<p><a href=\"#{Rusp.escape_html(request.path)}\">Load the current version</a></p>", status: 409
      end
    end

    # <%= offline_fields(@post) %> inside a form: the hidden fields its
    # writes are checked against (lock_version when the model has it, else
    # the updated_at the page was rendered with).
    def offline_fields(record)
      return Rusp.raw("") if record.nil? || !record.persisted?
      if record.has_attribute?("lock_version")
        name = record.model_name.param_key + "[lock_version]"
        return Rusp.raw("<input type=\"hidden\" name=\"#{Rusp.escape_html(name)}\" value=\"#{Rusp.escape_html(record.read_attribute("lock_version").to_s)}\">")
      end
      Rusp.raw("<input type=\"hidden\" name=\"_updated_at\" value=\"#{Rusp.escape_html(record.read_attribute("updated_at").to_s)}\">")
    end
  end
end

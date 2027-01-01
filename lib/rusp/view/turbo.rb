# Turbo support: Turbo Streams (HTTP responses and broadcasts over
# Rusp's cable WebSockets), Turbo Frames.
#
#   # an action answering a Turbo form submission
#   def create
#     @message = Message.create(message_params)
#     render_turbo_stream turbo_stream.append("messages", partial: "messages/message", locals: { message: @message }),
#                         turbo_stream.update("count", html: Message.count.to_s)
#   end
#
#   <%= turbo_stream_from "room", @room %>      (subscribes the page; needs `cable "/cable"`)
#   <%= turbo_frame_tag "edit_post" do %> ... <% end %>
#
#   class Message < ApplicationRecord
#     include Rusp::Broadcasts
#     after_create { broadcast_append_to "room" }  # renders messages/_message
#   end
#
# The page needs Turbo (`<%= turbo_include_tag %>`, the vendored Turbo 8
# under the MIT license) or Rusp's small client (`<%= rusp_javascript_tag %>`),
# which applies <turbo-stream> elements and subscribes stream sources itself
# when Turbo is absent.
module Rusp
  TURBO_STREAM_CONTENT_TYPE = "text/vnd.turbo-stream.html; charset=utf-8"
  TURBO_ACTIONS = %w[append prepend replace update remove before after refresh]

  # turbo_stream.append(...) etc.; each returns the <turbo-stream> HTML.
  class TurboStreams
    def initialize(view)
      @view = view
    end

    def append(target, content = nil, partial: nil, locals: nil, html: nil)
      action("append", target, content, partial, locals, html)
    end

    def prepend(target, content = nil, partial: nil, locals: nil, html: nil)
      action("prepend", target, content, partial, locals, html)
    end

    def replace(target, content = nil, partial: nil, locals: nil, html: nil)
      action("replace", target, content, partial, locals, html)
    end

    def update(target, content = nil, partial: nil, locals: nil, html: nil)
      action("update", target, content, partial, locals, html)
    end

    def before(target, content = nil, partial: nil, locals: nil, html: nil)
      action("before", target, content, partial, locals, html)
    end

    def after(target, content = nil, partial: nil, locals: nil, html: nil)
      action("after", target, content, partial, locals, html)
    end

    def remove(target)
      Rusp.raw(Turbo.stream_html("remove", Turbo.target_of(@view, target), nil))
    end

    def refresh
      Rusp.raw("<turbo-stream action=\"refresh\"></turbo-stream>")
    end

    def action(name, target, content, partial, locals, html)
      Rusp.raw(Turbo.stream_html(name, Turbo.target_of(@view, target), Turbo.content_html(@view, content, partial, locals, html)))
    end

    # A stream of a custom action, as turbo-rails writes it
    # (turbo_stream_action_tag(:redirect, url: "/x")): the actions a module
    # included in Turbo::Streams::TagBuilder adds are made of it.
    def turbo_stream_action_tag(action, target: nil, targets: nil, template: nil, **attributes)
      t = +"<turbo-stream action=\"#{Rusp.escape_html(action.to_s)}\""
      t << " target=\"#{Rusp.escape_html(Turbo.target_of(@view, target))}\"" unless target.nil?
      t << " targets=\"#{Rusp.escape_html(targets.to_s)}\"" unless targets.nil?
      t << Rusp.tag_attributes(attributes) unless attributes.empty?
      t << "><template>" << (template.nil? ? "" : Rusp.out(template).to_s) << "</template></turbo-stream>"
      Rusp.raw(t)
    end
  end

  module Turbo
    $rusp_turbo_guard = nil

    # Streams Turbo::StreamsChannel must turn away although their names are
    # signed: those another channel guards with its own authorization (a
    # room's messages, say, where membership is checked at subscription):
    #
    #   Rusp::Turbo.guard_streams { |name| !name.end_with?(":messages") }
    #
    # The block answers whether the stream may be subscribed here.
    def self.guard_streams(&block)
      $rusp_turbo_guard = block
      nil
    end

    #: (String) -> bool
    def self.stream_allowed?(name)
      g = $rusp_turbo_guard
      g.nil? || g.call(name) == true
    end

    # <turbo-stream action="append" target="messages"><template>...</template></turbo-stream>
    def self.stream_html(action, target, content)
      t = "<turbo-stream action=\"#{action}\" target=\"#{Rusp.escape_html(target)}\">"
      content.nil? ? t + "</turbo-stream>" : t + "<template>" + content + "</template></turbo-stream>"
    end

    def self.target_of(view, target)
      target.is_a?(Record) ? view.dom_id(target) : target.to_s
    end

    def self.content_html(view, content, partial, locals, html)
      return Rusp.out(html) unless html.nil?
      if partial
        return view.view_render(nil, partial: partial.to_s, locals: locals, object: content.is_a?(Record) ? content : nil).to_s
      end
      return "" if content.nil?
      return view.view_render(content, locals: locals).to_s if content.is_a?(Record)
      Rusp.out(content)
    end

    # The stream a list of streamables names: ["room", @room] -> "room:Room:5"
    def self.stream_name(streamables)
      parts = []
      streamables.each do |s|
        if s.is_a?(Array)
          parts << Turbo.stream_name(s)
        elsif s.is_a?(Record)
          parts << (RailsCompat.enabled? ? RailsCompat.gid_param(s.class.name.to_s, s.id.to_i) : "#{s.class.name}:#{s.to_param}")
        else
          parts << s.to_s
        end
      end
      parts.join(":")
    end

    # Signed so a page can only subscribe to streams the server rendered.
    def self.signed_stream_name(streamables)
      return RailsCompat.sign_stream(Turbo.stream_name(streamables)) if RailsCompat.enabled?
      data = Base64.urlsafe_encode64(Turbo.stream_name(streamables), padding: false)
      data + "--" + Rusp.hmac_sha256_hex(Rusp.secret + "turbo", data)
    end

    def self.verify_stream_name(signed)
      return RailsCompat.verify_stream(signed) if RailsCompat.enabled?
      sep = signed.rindex("--")
      return nil unless sep
      data = signed[0, sep].to_s
      mac = signed[(sep + 2)..].to_s
      return nil unless Rusp.secure_compare(mac, Rusp.hmac_sha256_hex(Rusp.secret + "turbo", data))
      Base64.urlsafe_decode64(data).force_encoding(Encoding::UTF_8)
    rescue ArgumentError
      nil
    end

    # A renderer for partials outside a request (broadcasts from models, jobs).
    def self.renderer
      v = Controller.rusp_build
      v.rusp_renderer_setup
      v
    end

    # Broadcasts one stream action to everyone subscribed with
    # turbo_stream_from (every worker process).
    def self.broadcast_action_to(streamables, action, target, content: nil, partial: nil, locals: nil, html: nil)
      v = Turbo.renderer
      body = action == "remove" ? nil : Turbo.content_html(v, content, partial, locals, html)
      Rusp.broadcast(Turbo.stream_name(streamables), Turbo.stream_html(action, Turbo.target_of(v, target), body))
    end

    def self.broadcast_append_to(*streamables, target:, partial: nil, locals: nil, html: nil, content: nil)
      broadcast_action_to(streamables, "append", target, content: content, partial: partial, locals: locals, html: html)
    end

    def self.broadcast_prepend_to(*streamables, target:, partial: nil, locals: nil, html: nil, content: nil)
      broadcast_action_to(streamables, "prepend", target, content: content, partial: partial, locals: locals, html: html)
    end

    def self.broadcast_replace_to(*streamables, target:, partial: nil, locals: nil, html: nil, content: nil)
      broadcast_action_to(streamables, "replace", target, content: content, partial: partial, locals: locals, html: html)
    end

    def self.broadcast_update_to(*streamables, target:, partial: nil, locals: nil, html: nil, content: nil)
      broadcast_action_to(streamables, "update", target, content: content, partial: partial, locals: locals, html: html)
    end

    def self.broadcast_remove_to(*streamables, target:)
      broadcast_action_to(streamables, "remove", target)
    end
  end

  # include Rusp::Broadcasts in a model: broadcast_append_to "room" renders
  # the record's partial (messages/_message, local `message`) into the
  # target (default: the table name, "messages"; dom_id for replace/remove).
  module Broadcasts
    def broadcast_append_to(*streamables, target: nil, partial: nil, locals: nil, html: nil)
      rusp_broadcast(streamables, "append", target, partial, locals, html)
    end

    def broadcast_prepend_to(*streamables, target: nil, partial: nil, locals: nil, html: nil)
      rusp_broadcast(streamables, "prepend", target, partial, locals, html)
    end

    def broadcast_replace_to(*streamables, target: nil, partial: nil, locals: nil, html: nil)
      rusp_broadcast(streamables, "replace", target, partial, locals, html)
    end

    def broadcast_update_to(*streamables, target: nil, partial: nil, locals: nil, html: nil)
      rusp_broadcast(streamables, "update", target, partial, locals, html)
    end

    def broadcast_before_to(*streamables, target:, partial: nil, locals: nil, html: nil)
      rusp_broadcast(streamables, "before", target, partial, locals, html)
    end

    def broadcast_after_to(*streamables, target:, partial: nil, locals: nil, html: nil)
      rusp_broadcast(streamables, "after", target, partial, locals, html)
    end

    def broadcast_remove_to(*streamables, target: nil)
      rusp_broadcast(streamables, "remove", target, nil, nil, nil)
    end

    # (turbo-rails' _later_ forms render in a job; here at once, after the commit)
    def broadcast_append_later_to(*streamables, target: nil, partial: nil, locals: nil)
      rusp_broadcast(streamables, "append", target, partial, locals, nil)
    end

    def broadcast_prepend_later_to(*streamables, target: nil, partial: nil, locals: nil)
      rusp_broadcast(streamables, "prepend", target, partial, locals, nil)
    end

    def broadcast_replace_later_to(*streamables, target: nil, partial: nil, locals: nil)
      rusp_broadcast(streamables, "replace", target, partial, locals, nil)
    end

    def broadcast_update_later_to(*streamables, target: nil, partial: nil, locals: nil)
      rusp_broadcast(streamables, "update", target, partial, locals, nil)
    end

    # Turbo 8's page refresh: the pages subscribed to the stream reload (morph).
    def broadcast_refresh_to(*streamables)
      Rusp.broadcast(Turbo.stream_name(streamables), "<turbo-stream action=\"refresh\"></turbo-stream>")
    end

    def broadcast_refresh_later_to(*streamables)
      broadcast_refresh_to(*streamables)
    end

    # To the record's own stream (turbo_stream_from @record).
    def broadcast_replace(target: nil, partial: nil, locals: nil)
      rusp_broadcast([self], "replace", target, partial, locals, nil)
    end

    def broadcast_remove
      rusp_broadcast([self], "remove", nil, nil, nil, nil)
    end

    def rusp_broadcast(streamables, action, target, partial, locals, html)
      v = Turbo.renderer
      tgt = target.nil? ? (action == "append" || action == "prepend" ? self.class.table_name.to_s : v.dom_id(self)) : Turbo.target_of(v, target)
      body = nil
      unless action == "remove"
        body = if html
                 Rusp.out(html)
               else
                 p = partial.nil? ? Rusp.partial_for(self) : partial.to_s
                 v.view_render(nil, partial: p, locals: locals, object: self).to_s
               end
      end
      Rusp.broadcast(Turbo.stream_name(streamables), Turbo.stream_html(action, tgt, body))
    end
  end

  class Controller
    def turbo_stream
      t = @rusp_turbo
      return t if t
      t = TurboStreams.new(self)
      @rusp_turbo = t
      t
    end

    # turbo_stream_action_tag in a view or helper, as turbo-rails has it
    def turbo_stream_action_tag(action, target: nil, targets: nil, template: nil, **attributes)
      turbo_stream.turbo_stream_action_tag(action, target: target, targets: targets, template: template, **attributes)
    end

    # Did the browser (Turbo) ask for a stream response?
    def turbo_stream_request?
      req = @request
      !req.nil? && req["accept"].to_s.include?("text/vnd.turbo-stream.html")
    end

    # render_turbo_stream turbo_stream.append(...), turbo_stream.remove(...)
    # With no streams, renders app/views/<controller>/<action>.turbo_stream.erb.
    def render_turbo_stream(*streams, status: 200)
      body = +""
      if streams.empty?
        name = @controller_path.to_s + "/" + @action_name.to_s + ".turbo_stream"
        @rendering_view = true
        rusp_view(name, body)
        @rendering_view = false
      else
        streams.each do |s|
          if s.is_a?(Array)
            s.each { |x| body << x.to_s }
          else
            body << s.to_s
          end
        end
      end
      render(html: body, status: status, content_type: TURBO_STREAM_CONTENT_TYPE)
    end

    # <turbo-cable-stream-source> subscribing this page to a stream.
    def turbo_stream_from(*streamables, channel: "Turbo::StreamsChannel")
      Rusp.raw("<turbo-cable-stream-source channel=\"#{Rusp.escape_html(channel.to_s)}\" " \
                "signed-stream-name=\"#{Rusp.escape_html(Turbo.signed_stream_name(streamables))}\"></turbo-cable-stream-source>")
    end

    # <%= turbo_frame_tag "post_5", src: post_path(@post), loading: "lazy" %>
    def turbo_frame_tag(id, src: nil, target: nil, loading: nil, **attrs)
      Rusp.raw("<turbo-frame#{rusp_frame_attrs(id, src, target, loading, attrs)}></turbo-frame>")
    end

    def turbo_frame_tag_block(__o, id, src: nil, target: nil, loading: nil, **attrs)
      __o << "<turbo-frame" << rusp_frame_attrs(id, src, target, loading, attrs) << ">"
      yield
      __o << "</turbo-frame>"
      ""
    end

    def rusp_frame_attrs(id, src, target, loading, attrs)
      fid = id.is_a?(Record) ? dom_id(id) : id.to_s
      s = +" id=\"#{Rusp.escape_html(fid)}\""
      s << " src=\"#{Rusp.escape_html(url_for(src))}\"" unless src.nil?
      s << " target=\"#{Rusp.escape_html(target.to_s)}\"" unless target.nil?
      s << " loading=\"#{Rusp.escape_html(loading.to_s)}\"" unless loading.nil?
      s << Rusp.tag_attributes(attrs) unless attrs.empty?
      s
    end

    # A bare controller used to render partials outside a request.
    def rusp_renderer_setup
      @controller_path = ""
      @action_name = ""
      @rendering_view = true
      @request = Rusp.synthetic_request
      @response = Response.new
    end
  end
end

# Turbo::StreamsChannel, the channel <turbo-cable-stream-source>
# elements subscribe with a signed stream name; Turbo::Streams::TagBuilder,
# what turbo_stream answers (custom actions are included in it).
module Turbo
  module Streams
    TagBuilder = Rusp::TurboStreams
  end

  class StreamsChannel < Rusp::Channel
    #: () -> bool
    def rusp_stateless?
      true
    end

    def subscribed
      name = Rusp::Turbo.verify_stream_name(params["signed_stream_name"].to_s)
      if name.nil? || !Rusp::Turbo.stream_allowed?(name)
        reject
      else
        stream_from(name)
      end
    end
  end
end

# `rusp build` registers the channel (build/live.rb) when the app uses
# turbo_stream_from, so API-only apps do not carry it.

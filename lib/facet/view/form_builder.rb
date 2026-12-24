# The form builder behind `form_with model: @post do |f|`.
#
#   <%= form_with model: @post, multipart: true do |f| %>
#     <%= f.label :title %> <%= f.text_field :title %> <%= f.error :title %>
#     <%= f.select :category, ["News", "Blog"], include_blank: true %>
#     <%= f.select :status, [["Draft", "d"], ["Live", "l"]], selected: "l" %>
#     <%= f.collection_select :author_id, @authors, :id, :name, prompt: true %>
#     <%= f.radio_button :kind, "short" %> <%= f.date_field :published_on %>
#     <%= f.file_field :cover %>
#     <%= f.fields_for :address, @post.address do |a| %> <%= a.text_field :city %> <% end %>
#     <%= f.submit %>
#   <% end %>
module Facet
  class FormBuilder
    attr_reader :object, :scope

    def initialize(view, object, scope)
      @view = view
      @object = object
      @scope = scope
      # "post[comments][0]" -> "post_comments_0_": the id prefix, made once
      # rather than per field.
      @id_prefix = scope.empty? ? "" : scope.gsub(/\]\[|\[|\]/, "_").delete_suffix("_") + "_"
    end

    def value_of(attr)
      o = @object
      return "" if o.nil?
      v = o.read_attribute(attr.to_s)
      v.nil? ? "" : v.to_s
    end

    def field_name(attr);  @scope.empty? ? attr.to_s : "#{@scope}[#{attr}]"; end
    def field_id(attr);    @scope.empty? ? attr.to_s : "#{@id_prefix}#{attr}"; end

    # The errors the object has for one attribute ([] without an object).
    def errors_on(attr)
      o = @object
      return [] if o.nil?
      o.errors[attr.to_s]
    end

    def extra_attrs(opts)
      opts.empty? ? "" : Facet.tag_attributes(opts)
    end

    def invalid_attr(attr)
      errors_on(attr).empty? ? "" : " aria-invalid=\"true\""
    end

    def label(attr, text = nil, **opts)
      Facet.raw("<label for=\"#{field_id(attr)}\"#{extra_attrs(opts)}>#{Facet.escape_html(text || Record.humanize(attr.to_s))}</label>")
    end

    def input(type, attr, opts = {})
      extra = opts.map { |k, v| " #{k}=\"#{Facet.escape_html(v.to_s)}\"" }.join
      val = type == "password" || type == "file" ? "" : value_of(attr)
      vattr = type == "file" ? "" : " value=\"#{Facet.escape_html(val)}\""
      Facet.raw("<input type=\"#{type}\" id=\"#{field_id(attr)}\" name=\"#{field_name(attr)}\"#{vattr}#{invalid_attr(attr)}#{extra}>")
    end

    def text_field(attr, **o);           input("text", attr, o); end
    def email_field(attr, **o);          input("email", attr, o); end
    def password_field(attr, **o);       input("password", attr, o); end
    def number_field(attr, **o);         input("number", attr, o); end
    def hidden_field(attr, **o);         input("hidden", attr, o); end
    def search_field(attr, **o);         input("search", attr, o); end
    def telephone_field(attr, **o);      input("tel", attr, o); end
    def url_field(attr, **o);            input("url", attr, o); end
    def color_field(attr, **o);          input("color", attr, o); end
    def range_field(attr, **o);          input("range", attr, o); end
    def time_field(attr, **o);           input("time", attr, o); end
    # <%= f.file_field :avatar %> / <%= f.file_field :photos, multiple: true, accept: "image/*" %>
    # (the form needs `multipart: true`). A file input carries no value.
    # The rich-text editor (Action Text's rich_text_area): a toolbar and a
    # contenteditable area (facet-rich-text.js) that keep a hidden field
    # with the HTML; without JavaScript, a plain textarea of the HTML.
    def rich_text_area(attr, placeholder: nil)
      id = field_id(attr)
      html = Facet::RichText.sanitize(value_of(attr))
      ph = placeholder.nil? ? "" : " data-placeholder=\"#{Facet.escape_html(placeholder.to_s)}\""
      buttons = [["bold", "B"], ["italic", "I"], ["formatBlock:h2", "H"], ["insertUnorderedList", "&bull;"],
                 ["insertOrderedList", "1."], ["formatBlock:blockquote", "&ldquo;"], ["formatBlock:pre", "&lt;/&gt;"],
                 ["createLink", "Link"], ["undo", "&#8630;"]]
      tb = buttons.map { |b| "<button type=\"button\" data-command=\"#{b[0]}\" tabindex=\"-1\">#{b[1]}</button>" }.join
      Facet.raw("<div class=\"facet-rich-text\" data-facet-rich-text=\"#{id}\">" \
                "<div class=\"facet-rich-text-toolbar\" hidden>#{tb}</div>" \
                "<div class=\"facet-rich-text-editor facet-content\" contenteditable=\"true\" role=\"textbox\" aria-multiline=\"true\" hidden#{ph}>#{html}</div>" \
                "<textarea id=\"#{id}\" name=\"#{field_name(attr)}\" rows=\"8\">#{Facet.escape_html(html)}</textarea></div>")
    end

    # direct_upload: true -- the browser sends the file to storage itself
    # (facet-direct-upload.js); the form then carries the blob's signed id.
    def file_field(attr, multiple: false, accept: nil, direct_upload: false)
      name = field_name(attr) + (multiple ? "[]" : "")
      extra = multiple ? " multiple" : ""
      extra += " accept=\"#{Facet.escape_html(accept.to_s)}\"" unless accept.nil?
      extra += " data-direct-upload-url=\"/facet/storage/direct_uploads\"" if direct_upload
      Facet.raw("<input type=\"file\" id=\"#{field_id(attr)}\" name=\"#{name}\"#{extra}>")
    end

    # Stored datetimes ("2026-12-22 10:00:00") show as their date part.
    def date_field(attr, **o)
      v = value_of(attr)
      extra = o.map { |k, x| " #{k}=\"#{Facet.escape_html(x.to_s)}\"" }.join
      Facet.raw("<input type=\"date\" id=\"#{field_id(attr)}\" name=\"#{field_name(attr)}\" value=\"#{Facet.escape_html(v[0, 10].to_s)}\"#{invalid_attr(attr)}#{extra}>")
    end

    def datetime_field(attr, **o)
      v = value_of(attr).sub(" ", "T")
      extra = o.map { |k, x| " #{k}=\"#{Facet.escape_html(x.to_s)}\"" }.join
      Facet.raw("<input type=\"datetime-local\" id=\"#{field_id(attr)}\" name=\"#{field_name(attr)}\" value=\"#{Facet.escape_html(v[0, 16].to_s)}\"#{invalid_attr(attr)}#{extra}>")
    end

    def text_area(attr, rows: 6, **opts)
      Facet.raw("<textarea id=\"#{field_id(attr)}\" name=\"#{field_name(attr)}\" rows=\"#{rows}\"#{invalid_attr(attr)}#{extra_attrs(opts)}>#{Facet.escape_html(value_of(attr))}</textarea>")
    end

    def check_box(attr)
      checked = Record.truthy?(@object.nil? ? nil : @object.read_attribute(attr.to_s)) ? " checked" : ""
      Facet.raw("<input type=\"hidden\" name=\"#{field_name(attr)}\" value=\"0\">" \
                "<input type=\"checkbox\" id=\"#{field_id(attr)}\" name=\"#{field_name(attr)}\" value=\"1\"#{checked}>")
    end

    def radio_button(attr, value, **opts)
      v = value.to_s
      checked = value_of(attr) == v ? " checked" : ""
      rid = "#{field_id(attr)}_#{v.downcase.gsub(/[^a-z0-9]+/, "_")}"
      Facet.raw("<input type=\"radio\" id=\"#{rid}\" name=\"#{field_name(attr)}\" value=\"#{Facet.escape_html(v)}\"#{checked}#{extra_attrs(opts)}>")
    end

    # choices: ["a", "b"] | [["Label", "value"], ...] | { "Label" => "value" }
    def select(attr, choices, selected: nil, include_blank: false, prompt: nil, **opts)
      cur = selected.nil? ? value_of(attr) : selected.to_s
      html = +""
      html << "<option value=\"\">#{Facet.escape_html(prompt_text(prompt))}</option>" if prompt && prompt != false
      html << "<option value=\"\">#{include_blank.is_a?(String) ? Facet.escape_html(include_blank) : ""}</option>" if include_blank && include_blank != false
      if choices.is_a?(Hash)
        choices.each { |label, val| html << option_tag(label.to_s, val.to_s, cur) }
      else
        choices.each do |c|
          if c.is_a?(Array)
            html << option_tag(c[0].to_s, c[1].to_s, cur)
          else
            html << option_tag(c.to_s, c.to_s, cur)
          end
        end
      end
      Facet.raw("<select id=\"#{field_id(attr)}\" name=\"#{field_name(attr)}\"#{invalid_attr(attr)}#{extra_attrs(opts)}>#{html}</select>")
    end

    # collection_select :author_id, Author.all, :id, :name
    # (records: the two methods name attributes, read without reflection)
    def collection_select(attr, collection, value_method, text_method, selected: nil, include_blank: false, prompt: nil, **opts)
      pairs = []
      collection.each do |item|
        pairs << [Facet.attribute_of(item, text_method.to_s), Facet.attribute_of(item, value_method.to_s)]
      end
      select(attr, pairs, selected: selected, include_blank: include_blank, prompt: prompt, **opts)
    end

    def option_tag(label, value, cur)
      sel = value == cur ? " selected" : ""
      "<option value=\"#{Facet.escape_html(value)}\"#{sel}>#{Facet.escape_html(label)}</option>"
    end

    def prompt_text(prompt)
      prompt.is_a?(String) ? prompt : Facet::I18n.t("helpers.select.prompt")
    end

    def submit(text = nil, **opts)
      o = @object
      t = text
      if t.nil?
        model = o ? o.class.name.to_s.split("::").last.to_s : ""
        t = Facet::I18n.t(o && o.persisted? ? "helpers.submit.update" : "helpers.submit.create", model: model).strip
      end
      Facet.raw("<button type=\"submit\"#{extra_attrs(opts)}>#{Facet.escape_html(t.to_s)}</button>")
    end

    def errors
      o = @object
      return Facet.raw("") if o.nil? || o.errors.empty?
      items = o.errors.full_messages.map { |m| "<li>#{Facet.escape_html(m)}</li>" }.join
      Facet.raw("<div class=\"errors\"><ul>#{items}</ul></div>")
    end

    # The messages for one field: <div class="field-error">Title can't be blank</div>
    def error(attr, **opts)
      list = errors_on(attr)
      return Facet.raw("") if list.empty?
      msg = Record.humanize(attr.to_s) + " " + list.join(", ")
      cls = opts[:class] || "field-error"
      Facet.raw("<div class=\"#{Facet.escape_html(cls.to_s)}\" id=\"#{field_id(attr)}_error\">#{Facet.escape_html(msg)}</div>")
    end

    # Nested fields: names become post[address][city]; with `index:`,
    # post[comments][0][body] (has_many style).
    #   <%= f.fields_for :address, @post.address do |a| %> ... <% end %>
    def fields_for(__o, name, object = nil, index: nil)
      sc = index.nil? ? "#{field_name(name)}" : "#{field_name(name)}[#{index}]"
      yield FormBuilder.new(@view, object, sc)
      ""
    end
  end

  # A record attribute by name, for collection_select and friends (no
  # reflection: records keep attributes in a table; `id` included).
  def self.attribute_of(item, name)
    if item.is_a?(Array)
      return item[name == "id" || name == "first" ? 0 : 1].to_s
    end
    v = item.read_attribute(name)
    v.nil? ? "" : v.to_s
  end
end

# The form builder behind `form_with model: @post do |f|`.
module Facet
  class FormBuilder
    def initialize(view, object, scope)
      @view = view
      @object = object
      @scope = scope
    end

    def value_of(attr)
      o = @object
      return "" if o.nil?
      v = o.read_attribute(attr.to_s)
      v.nil? ? "" : v.to_s
    end

    def field_name(attr);  @scope.empty? ? attr.to_s : "#{@scope}[#{attr}]"; end
    def field_id(attr);    @scope.empty? ? attr.to_s : "#{@scope}_#{attr}"; end

    def label(attr, text = nil)
      Facet.raw("<label for=\"#{field_id(attr)}\">#{Facet.escape_html(text || Record.humanize(attr.to_s))}</label>")
    end

    def input(type, attr, opts = {})
      extra = opts.map { |k, v| " #{k}=\"#{Facet.escape_html(v.to_s)}\"" }.join
      val = type == "password" ? "" : value_of(attr)
      Facet.raw("<input type=\"#{type}\" id=\"#{field_id(attr)}\" name=\"#{field_name(attr)}\" value=\"#{Facet.escape_html(val)}\"#{extra}>")
    end

    def text_field(attr, **o);     input("text", attr, o); end
    def email_field(attr, **o);    input("email", attr, o); end
    def password_field(attr, **o); input("password", attr, o); end
    def number_field(attr, **o);   input("number", attr, o); end
    def hidden_field(attr, **o);   input("hidden", attr, o); end

    def text_area(attr, rows: 6)
      Facet.raw("<textarea id=\"#{field_id(attr)}\" name=\"#{field_name(attr)}\" rows=\"#{rows}\">#{Facet.escape_html(value_of(attr))}</textarea>")
    end

    def check_box(attr)
      checked = Record.truthy?(@object.nil? ? nil : @object.read_attribute(attr.to_s)) ? " checked" : ""
      Facet.raw("<input type=\"hidden\" name=\"#{field_name(attr)}\" value=\"0\">" \
                "<input type=\"checkbox\" id=\"#{field_id(attr)}\" name=\"#{field_name(attr)}\" value=\"1\"#{checked}>")
    end

    def select(attr, choices)
      cur = value_of(attr)
      opts = choices.map do |c|
        sel = c.to_s == cur ? " selected" : ""
        "<option value=\"#{Facet.escape_html(c.to_s)}\"#{sel}>#{Facet.escape_html(c.to_s)}</option>"
      end.join
      Facet.raw("<select id=\"#{field_id(attr)}\" name=\"#{field_name(attr)}\">#{opts}</select>")
    end

    def submit(text = nil)
      t = text || (@object && @object.persisted? ? "Update" : "Create") + (@object ? " " + @object.class.name.to_s : "")
      Facet.raw("<button type=\"submit\">#{Facet.escape_html(t)}</button>")
    end

    def errors
      o = @object
      return Facet.raw("") if o.nil? || o.errors.empty?
      items = o.errors.full_messages.map { |m| "<li>#{Facet.escape_html(m)}</li>" }.join
      Facet.raw("<div class=\"errors\"><ul>#{items}</ul></div>")
    end
  end
end

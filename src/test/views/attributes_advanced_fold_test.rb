require "test_helper"

# Parameters flagged "advanced" are drawn last in their card, inside a closed "More parameters" <details>.
class AttributesAdvancedFoldTest < ActionView::TestCase
  include ApplicationHelper

  def content_security_policy_nonce = "test-nonce"

  def render_attrs(h_attrs)
    @attr_layout = [{ "horiz_elements" => [{ "attr_list" => h_attrs.keys }] }]
    @h_attrs = h_attrs
    @h_attr_vals = {}
    render partial: "projects/views/attributes"
  end

  test "advanced parameters go last, inside a closed fold, and keep their inputs" do
    html = render_attrs(
      "seed" => { "label" => "Random seed", "widget" => "textfield", "default" => 42, "advanced" => true },
      "resolution" => { "label" => "Resolution", "widget" => "textfield", "default" => "0.8" },
      "metric" => { "label" => "Distance metric", "widget" => "select", "default" => "cosine", "not_null" => true,
                    "list" => [%w[Cosine cosine], %w[Euclidean euclidean]], "advanced" => true }
    )
    doc = Nokogiri::HTML.fragment(html)
    fold = doc.at_css("details[data-advanced-params]")
    assert fold, "a fold is drawn"
    refute fold.key?("open"), "closed by default"
    assert_includes fold.at_css("summary").text, "More parameters (2)"
    assert_equal %w[seed metric], fold.css("[data-attr-name]").map { |n| n["data-attr-name"] }
    assert doc.at_css("#form-container_resolution"), "the normal parameter is drawn"
    assert_nil doc.at_css("#form-container_resolution").ancestors("details").first, "outside the fold"
    assert fold.at_css('[name="attrs[seed]"]'), "folded fields are still form inputs"
  end

  test "no fold without advanced parameters; a required one with no default stays in view" do
    html = render_attrs(
      "resolution" => { "label" => "Resolution", "widget" => "textfield", "default" => "0.8" },
      "k" => { "label" => "K", "widget" => "textfield", "not_null" => true, "advanced" => true }
    )
    assert_nil Nokogiri::HTML.fragment(html).at_css("details[data-advanced-params]")
  end

  test "form_attr_advanced? keeps required_if and hidden fields in view" do
    assert form_attr_advanced?("seed", { "widget" => "textfield", "advanced" => true, "default" => 1 })
    refute form_attr_advanced?("seed", { "widget" => "textfield", "default" => 1 })
    refute form_attr_advanced?("x", { "widget" => "hidden", "advanced" => true })
    refute form_attr_advanced?("s", { "widget" => "textfield", "advanced" => true,
                                      "constraints" => { "required_if" => [{ "attr" => "a", "equals" => "b" }] } })
  end
end

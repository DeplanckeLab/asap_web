require 'test_helper'

# Integration methods offered on the integrate form and passed to integration.v8.R --method.
class IntegrationMethodsTest < ActiveSupport::TestCase
  test 'scVI is an integration method with its label' do
    assert_includes Basic::INTEGRATION_METHODS, 'scvi'
    assert_equal 'scVI', Basic.integration_method_label({ 'integrate_method' => 'scvi' })
    assert_equal %w[harmony cca rpca scvi uncorrected], Basic::INTEGRATION_METHODS
  end

  test 'the integrate form offers every integration method' do
    form = File.read(Rails.root.join('app/views/projects/_integrate_form.html.erb'))
    Basic::INTEGRATION_METHODS.each do |m|
      assert_includes form, "['#{Basic::INTEGRATION_METHOD_LABELS[m]}', '#{m}']"
    end
  end
end

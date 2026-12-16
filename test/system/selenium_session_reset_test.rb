require "application_system_test_case"

class SeleniumSessionResetTest < ApplicationSystemTestCase
  test "reset clears cookies and browser storage before the next session" do
    visit new_session_path
    page.execute_script(<<~JS)
      document.cookie = 'reset_check=present; path=/';
      localStorage.setItem('reset_check', 'present');
      sessionStorage.setItem('reset_check', 'present');
    JS
    assert_includes page.evaluate_script("document.cookie"), "reset_check=present"
    assert_equal "present", page.evaluate_script("localStorage.getItem('reset_check')")
    assert_equal "present", page.evaluate_script("sessionStorage.getItem('reset_check')")

    Capybara.reset_sessions!
    visit new_session_path

    refute_includes page.evaluate_script("document.cookie"), "reset_check=present"
    assert_nil page.evaluate_script("localStorage.getItem('reset_check')")
    assert_nil page.evaluate_script("sessionStorage.getItem('reset_check')")
  end
end

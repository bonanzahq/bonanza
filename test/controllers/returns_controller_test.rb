# ABOUTME: Integration tests for ReturnsController.
# ABOUTME: Covers index rendering, take_back action, and authorization.

require "test_helper"

class ReturnsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @department = create(:department, staffed: true)
    @user = create(:user, department: @department)
    User.current_user = @user

    @borrower = create(:borrower, :with_tos)
    @lending = create(:lending, :completed, user: @user, department: @department, borrower: @borrower)
    @parent_item = create(:parent_item, department: @department)
    @item = create(:item, parent_item: @parent_item, quantity: 0, status: :lent)
    @line_item = create(:line_item, lending: @lending, item: @item, quantity: 1)
  end

  # -- index --

  test "index requires authentication" do
    get return_path
    assert_redirected_to new_user_session_path
  end

  test "index returns 200 for authenticated member" do
    sign_in @user
    get return_path
    assert_response :success
  end

  test "index renders with pending returns" do
    sign_in @user
    get return_path
    assert_response :success
    assert_select "body"
  end

  test "index renders with overdue returns" do
    @lending.update_columns(lent_at: 30.days.ago, duration: 7)
    sign_in @user
    get return_path
    assert_response :success
  end

  test "index renders empty state when no returns" do
    @line_item.update_column(:returned_at, Time.current)
    @lending.update_column(:returned_at, Time.current)

    sign_in @user
    get return_path
    assert_response :success
  end

  test "guest cannot read index" do
    guest = create(:user, :guest, department: @department)
    sign_in guest
    get return_path
    assert_redirected_to public_home_page_path
  end

  # -- take_back --

  test "take_back returns item and sets returned_at" do
    sign_in @user
    post take_back_path, params: { line_item_id: @line_item.id, quantity: "1" }

    @line_item.reload
    @item.reload
    assert @line_item.returned_at.present?
    assert_equal 1, @item.quantity
  end

  test "take_back form offers optional return details for each item" do
    other_item = create(:item, parent_item: @parent_item, quantity: 0, status: :lent)
    other_line_item = create(:line_item, lending: @lending, item: other_item, quantity: 1)
    sign_in @user
    get return_path

    assert_response :success
    [@line_item, other_line_item].each do |line_item|
      assert_select "form[action='#{take_back_path}']:has(input[name='line_item_id'][value='#{line_item.id}'])" do
        assert_select "label[for='return_note_#{line_item.id}']"
        assert_select "input#return_note_#{line_item.id}[name='note']:not([required])"
        assert_select "label[for='return_condition_#{line_item.id}']"
        assert_select "select#return_condition_#{line_item.id}[name='condition']:not([required])" do
          assert_select "option[value='']"
          ItemHistory.conditions.each_key do |condition|
            assert_select "option[value='#{condition}']", text: I18n.t(condition, scope: :condition)
          end
        end
      end
    end
  end

  test "take_back records return details in the item's history" do
    @item.update_column(:note, "Allgemeine Notiz")
    sign_in @user
    assert_difference "@item.item_histories.count", 1 do
      post take_back_path, params: { line_item_id: @line_item.id, quantity: "1", note: "kleiner Kratzer", condition: "flawed" }
    end

    assert_redirected_to return_path
    assert @line_item.reload.returned_at.present?
    assert_equal 1, @item.reload.quantity
    assert_equal "flawed", @item.condition
    assert @item.available?
    assert_equal "Allgemeine Notiz", @item.note
    history = @item.item_histories.find_by!(status: :returned, line_item: @line_item)
    assert_equal "kleiner Kratzer", history.note
    assert_equal "flawed", history.condition

    get parent_item_path(@parent_item)
    assert_response :success
    assert_select ".history .bnz-card", text: /Zurückgegeben/ do
      assert_select ".identifier.flawed[title='#{I18n.t('flawed', scope: :condition)}']", text: /beschädigt/
      assert_select ".left", text: /kleiner Kratzer/, count: 1
    end
  end

  test "take_back accepts return details from a Turbo form" do
    @item.update_column(:condition, Item.conditions[:flawed])
    sign_in @user
    post take_back_path, params: { line_item_id: @line_item.id, quantity: "1", note: "kleiner Kratzer", condition: "flawed" }, headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }

    assert_response :success
    assert_equal "text/vnd.turbo-stream.html", response.media_type
    assert_select ".toast-body", text: "Artikel zurückgenommen!"
    assert_equal "flawed", @item.reload.condition
    history = @item.item_histories.find_by!(status: :returned, line_item: @line_item)
    assert_equal "kleiner Kratzer", history.note
    assert_equal "flawed", history.condition
  end

  test "take_back accepts blank return details" do
    @item.update_columns(note: "Allgemeine Notiz", condition: Item.conditions[:flawed])
    sign_in @user
    post take_back_path, params: { line_item_id: @line_item.id, quantity: "1", note: "", condition: "" }

    assert_redirected_to return_path
    assert @line_item.reload.returned_at.present?
    assert_equal 1, @item.reload.quantity
    assert_equal "Allgemeine Notiz", @item.note
    assert_equal "flawed", @item.condition
    history = @item.item_histories.find_by!(status: :returned, line_item: @line_item)
    assert_nil history.note
    assert_equal "flawed", history.condition
  end

  test "take_back keeps optional details with their own line items" do
    @item.update_columns(uid: nil, quantity: 2, status: Item.statuses[:available])
    @line_item.update_column(:quantity, 3)
    other_item = create(:item, parent_item: @parent_item, quantity: 0, status: :lent)
    other_line_item = create(:line_item, lending: @lending, item: other_item, quantity: 1)
    sign_in @user

    post take_back_path, params: { line_item_id: @line_item.id, quantity: "2", note: "nur diese Notiz", condition: "" }
    assert_redirected_to return_path
    assert_equal 4, @item.reload.quantity
    assert_equal "flawless", @item.condition
    assert @item.available?
    assert_nil @lending.reload.returned_at
    assert_nil other_line_item.reload.returned_at
    first_history = @item.item_histories.find_by!(status: :returned, line_item: @line_item)
    assert_equal "nur diese Notiz", first_history.note

    post take_back_path, params: { line_item_id: other_line_item.id, quantity: "1", note: "", condition: "broken" }
    assert_redirected_to return_path
    assert @lending.reload.returned_at.present?
    assert_equal "broken", other_item.reload.condition
    assert other_item.available?
    second_history = other_item.item_histories.find_by!(status: :returned, line_item: other_line_item)
    assert_nil second_history.note
    assert_equal "broken", second_history.condition
    assert_equal "nur diese Notiz", first_history.reload.note
  end

  test "take_back rejects an invalid condition without returning the item" do
    sign_in @user
    assert_no_difference "ItemHistory.count" do
      post take_back_path, params: { line_item_id: @line_item.id, quantity: "1", note: "kleiner Kratzer", condition: "unknown" }, headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }
    end

    assert_redirected_to return_path
    assert flash[:alert].present?
    assert_nil @line_item.reload.returned_at
    assert_nil @lending.reload.returned_at
    assert_equal 0, @item.reload.quantity
    assert_equal "flawless", @item.condition
    assert @item.lent?
  end

  test "take_back rejects a malformed condition without returning the item" do
    sign_in @user
    [["flawed"], [], { value: "flawed" }, 1].each do |condition|
      assert_no_difference "ItemHistory.count" do
        post take_back_path, params: { line_item_id: @line_item.id, quantity: "1", condition: condition }
      end

      assert_redirected_to return_path
      assert flash[:alert].present?
      assert_nil @line_item.reload.returned_at
      assert_equal 0, @item.reload.quantity
    end
  end

  test "take_back rejects missing quantity" do
    sign_in @user
    post take_back_path, params: { line_item_id: @line_item.id }
    assert_redirected_to return_path
    assert flash[:alert].present?
  end

  test "take_back ignores unpermitted params" do
    sign_in @user
    post take_back_path, params: { line_item_id: @line_item.id, quantity: "1", evil_param: "injected" }

    @line_item.reload
    @item.reload
    assert @line_item.returned_at.present?
    assert_equal 1, @item.quantity
  end

  test "take_back guest cannot take back items" do
    guest = create(:user, :guest, department: @department)
    sign_in guest
    post take_back_path, params: { line_item_id: @line_item.id, quantity: "1" }
    assert_redirected_to public_home_page_path
  end
end

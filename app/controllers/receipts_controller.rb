class ReceiptsController < ApplicationController
  include Receipts::RegistrationOperation

  before_action :authenticate_user!
  before_action :set_receipt, only: [ :show, :edit, :update, :destroy ]
  before_action :block_processing_receipt, only: [ :show, :edit, :update ]
  rate_limit to: 10,
             within: 1.hour,
             by: :rate_limit_current_user_key,
             with: :rate_limit_exceeded,
             store: ApplicationController::RateLimitStore,
             name: "receipt-upload/user",
             only: :upload,
             if: :rate_limit_signed_in?
  before_action :issue_receipt_registration_token, only: [ :new, :new_upload ]
  around_action :with_receipt_registration_operation, only: [ :create, :upload ]

  MAX_SEARCH_QUERY_LENGTH = 100
  RECEIPT_FORM_FINGERPRINT_MAX_BYTES = 65_536
  ITEM_PRICING_DETAIL_INPUT_FIELDS = %w[
    reference_price_amount
    reference_quantity
    quantity_unit_raw
    reference_quantity_unit_raw
  ].freeze
  SUSPICIOUS_SEARCH_PATTERN = /(--|;|\/\*|\*\/|\b(drop|delete|insert|update|alter|truncate|union|select)\b)/i

  def index
    @query = normalize_search_query(params[:q])
    log_suspicious_search_query(@query) if suspicious_search_query?(@query)

    search_validation = Receipts::SearchForm.call(@query)
    unless search_validation.valid?
      render_invalid_search_query
      return
    end

    prepare_receipt_index_query(current_user.receipts.active_for_user)
    receipts_scope = @receipt_index_query.scope

    @pagy, @receipts = pagy(:offset, receipts_scope, limit: @per_page)
    return if redirect_to_canonical_receipts_page_if_needed

    preload_receipt_index_associations
    assign_receipts_index_summary(receipts_scope)
    assign_receipt_index_count_summary
    if realtime_search_request?
      no_store
      render :index, layout: false
    end
  end

  def processing_cards
    result = Receipts::ProcessingCardsQuery.call(
      user: current_user,
      public_ids: params[:public_ids],
      state_revisions: params[:state_revisions]
    )

    response.headers["Cache-Control"] = "no-store"
    render turbo_stream: result.entries.filter_map { |entry|
      receipt = entry.receipt

      if receipt
        analysis_run = entry.analysis_run
        phase_presenter = Receipts::ProcessingPhasePresenter.new(receipt: receipt, analysis_run: analysis_run)
        next if entry.requested_state_revision == phase_presenter.state_revision.to_s

        turbo_stream.replace(
          receipt.dom_target_id,
          partial: "shared/receipts/receipt_card",
          locals: {
            receipt: receipt,
            analysis_run: analysis_run
          }
        )
      else
        turbo_stream.remove("receipt_#{entry.public_id}")
      end
    }
  end

  def show
  end

  def select_input_method
    set_external_service_states
  end

  def new
    @receipt = current_user.receipts.new
    @receipt.receipt_items.build
    prepare_receipt_form_presenter
  end

  def new_upload
    set_external_service_states
    @receipt = current_user.receipts.new
    prepare_upload_page_presenter
  end

  def upload
    set_external_service_states
    prepare_upload_page_presenter

    if ExternalServices.down?(:ocr)
      @receipt = current_user.receipts.new
      flash.now[:alert] = t("flash.receipts.ocr_unavailable")
      render :new_upload, status: :unprocessable_content, formats: :html
      return
    end

    if batch_upload_requested?
      handle_batch_upload
      return
    end

    if storage_quota_exceeded_for?(uploaded_receipt_image)
      @receipt = current_user.receipts.new
      @receipt.errors.add(:image, :storage_quota_exceeded)
      flash.now[:alert] = storage_quota_exceeded_message_for(uploaded_receipt_image)
      render :new_upload, status: :unprocessable_content, formats: :html
      return
    end

    begin
      result = Receipts::Uploads.single(user: current_user, image: uploaded_receipt_image, operation: @registration_operation)
    rescue Usage::LimitExceeded
      render_upload_usage_limit_exceeded
      return
    end
    @receipt = result.receipt

    if result.saved?
      if result.enqueue_succeeded?
        redirect_to receipts_path, **temporary_notice_options(t("flash.receipts.enqueued"))
      else
        redirect_to receipts_path, alert: t("flash.receipts.analysis_enqueue_failed")
      end
    else
      record_invalid_receipt_upload_security_event(uploaded_receipt_image, @receipt.errors)
      Rails.logger.warn(
        "[ReceiptUpload] failed user_id=#{current_user.id} errors=#{@receipt.errors.full_messages.join(', ')}"
      )
      flash.now[:alert] = @receipt.errors.full_messages
      render :new_upload, status: :unprocessable_content, formats: :html
    end
  end

  def create
    carry_receipt_form_initial_purchase_input_fingerprint
    carry_receipt_form_raw_percentage_inputs
    carry_receipt_form_raw_item_pricing_inputs
    rebuild_blank_item_row_after_failure = blank_new_receipt_item_rows_submitted?
    rebuild_blank_adjustment_row_after_failure = blank_new_receipt_adjustment_rows_submitted?
    @receipt = current_user.receipts.new
    prepare_receipt_calculation_context
    begin
      source_params = normalized_receipt_params.to_h
    rescue Receipts::NumericInput::InvalidValue
      render_invalid_numeric_input(
        template: :new,
        rebuild_blank_item_row_after_failure: true,
        rebuild_blank_adjustment_row_after_failure: rebuild_blank_adjustment_row_after_failure
      )
      return
    rescue Receipts::Editing::InvalidItemSourceError
      render_invalid_item_pricing_source(
        receipt_params.to_h,
        template: :new,
        rebuild_blank_item_row_after_failure: rebuild_blank_item_row_after_failure,
        rebuild_blank_adjustment_row_after_failure: rebuild_blank_adjustment_row_after_failure
      )
      return
    end
    remember_confirmed_discount_clear_submission

    unless resolve_receipt_calculation_settings(source_params, context: :manual)
      render_invalid_item_pricing_source(
        source_params,
        template: :new,
        rebuild_blank_item_row_after_failure: rebuild_blank_item_row_after_failure,
        rebuild_blank_adjustment_row_after_failure: rebuild_blank_adjustment_row_after_failure
      )
      return
    end

    if manual_child_count_limit_exceeded?(source_params)
      render_manual_child_count_limit_exceeded(
        source_params,
        template: :new,
        rebuild_blank_item_row_after_failure: rebuild_blank_item_row_after_failure,
        rebuild_blank_adjustment_row_after_failure: rebuild_blank_adjustment_row_after_failure
      )
      return
    end

    if manual_amount_limit_exceeded?(source_params, context: :manual, source_only: true)
      render_manual_amount_limit_exceeded(
        source_params,
        manual_amount_limit_violations(source_params, context: :manual, source_only: true),
        template: :new,
        rebuild_blank_item_row_after_failure: rebuild_blank_item_row_after_failure,
        rebuild_blank_adjustment_row_after_failure: rebuild_blank_adjustment_row_after_failure
      )
      return
    end

    persistence_params = source_params.deep_dup
    persistence_params["image"] = source_params["image"] if source_params.key?("image")
    begin
      amount_result = apply_amount_calculation!(source_params, attributes: persistence_params, context: :manual)
    rescue ReceiptAmountService::InvalidItemSourceError, Receipts::Editing::InvalidItemSourceError
      render_invalid_item_pricing_source(
        source_params,
        template: :new,
        rebuild_blank_item_row_after_failure: rebuild_blank_item_row_after_failure,
        rebuild_blank_adjustment_row_after_failure: rebuild_blank_adjustment_row_after_failure
      )
      return
    end
    if manual_amount_limit_exceeded?(persistence_params, context: :manual)
      render_manual_amount_limit_exceeded(
        source_params,
        manual_amount_limit_violations(persistence_params, context: :manual),
        template: :new,
        rebuild_blank_item_row_after_failure: rebuild_blank_item_row_after_failure,
        rebuild_blank_adjustment_row_after_failure: rebuild_blank_adjustment_row_after_failure
      )
      return
    end
    consistency_guard = receipt_edit_save_consistency_guard(persistence_params, amount_result)
    unless consistency_guard.consistent?
      render_manual_amount_consistency_error!(
        source_params,
        template: :new,
        rebuild_blank_adjustment_row_after_failure: rebuild_blank_adjustment_row_after_failure
      )
      return
    end
    persistence_params["review_reasons"] = (
      manual_update_blocking_review_reasons(amount_result) + consistency_guard.review_reasons
    ).uniq
    apply_current_image_retention_snapshot!(
      persistence_params,
      purge_eligible: persistence_params["image"].present?
    )

    items_missing = manual_receipt_items_missing?(source_params, context: :manual)
    begin
      result = Receipts::Editing.create_manual(
        receipt: @receipt,
        attributes: persistence_params,
        source_attributes: source_params,
        user: current_user,
        items_missing: items_missing,
        operation: @registration_operation
      )
    rescue Usage::LimitExceeded
      render_manual_receipt_usage_limit_exceeded(
        rebuild_blank_item_row_after_failure: rebuild_blank_item_row_after_failure,
        rebuild_blank_adjustment_row_after_failure: rebuild_blank_adjustment_row_after_failure
      )
      return
    end

    if result.items_missing?
      prepare_manual_receipt_items_missing_error!(source_params)
      build_receipt_item_row_for_render if rebuild_blank_item_row_after_failure && @receipt.receipt_items.empty?
      build_receipt_adjustment_row_for_render if rebuild_blank_adjustment_row_after_failure
      prepare_receipt_form_presenter
      flash.now[:alert] = @receipt.errors.full_messages
      render :new, status: :unprocessable_content, formats: :html
      return
    end

    if result.saved?
      redirect_to receipts_path, **temporary_notice_options(t("flash.receipts.create"))
    else
      replace_manual_amount_errors!(source_params)
      build_receipt_item_row_for_render if rebuild_blank_item_row_after_failure && @receipt.receipt_items.empty?
      build_receipt_adjustment_row_for_render if rebuild_blank_adjustment_row_after_failure
      prepare_receipt_form_presenter
      flash.now[:alert] = @receipt.errors.full_messages
      render :new, status: :unprocessable_content, formats: :html
    end
  end

  def edit
    prepare_receipt_form_presenter
  end

  def update
    prepare_receipt_calculation_context
    carry_receipt_form_initial_purchase_input_fingerprint
    carry_receipt_form_raw_percentage_inputs
    carry_receipt_form_raw_item_pricing_inputs
    @receipt_form_adjustment_absence_confirmed = receipt_form_adjustment_absence_confirmed?
    rebuild_blank_adjustment_row_after_failure = blank_new_receipt_adjustment_rows_submitted?

    if storage_quota_exceeded_for?(uploaded_receipt_image, excluding_blob: existing_receipt_image_blob)
      @receipt.errors.add(:image, :storage_quota_exceeded)
      prepare_receipt_form_presenter(submitted_params: receipt_params.to_h)
      flash.now[:alert] = storage_quota_exceeded_message_for(
        uploaded_receipt_image,
        excluding_blob: existing_receipt_image_blob
      )
      render :edit, status: :unprocessable_content, formats: :html
      return
    end

    begin
      update_params = normalized_receipt_params.to_h
    rescue Receipts::NumericInput::InvalidValue
      render_invalid_numeric_input(
        template: :edit,
        rebuild_blank_adjustment_row_after_failure: rebuild_blank_adjustment_row_after_failure
      )
      return
    rescue Receipts::Editing::InvalidItemSourceError
      render_invalid_item_pricing_source(
        receipt_params.to_h,
        template: :edit,
        rebuild_blank_adjustment_row_after_failure: rebuild_blank_adjustment_row_after_failure
      )
      return
    end
    remember_confirmed_discount_clear_submission
    if stale_edit_submission?(update_params)
      render_stale_edit_conflict(submitted_params: update_params)
      return
    end

    begin
      receipt_edit_save_input(update_params)
    rescue Receipts::Editing::ConflictError
      render_nested_child_conflict(
        submitted_params: update_params,
        rebuild_blank_adjustment_row_after_failure: rebuild_blank_adjustment_row_after_failure
      )
      return
    end
    unless resolve_receipt_calculation_settings(update_params, context: :edit_save)
      render_invalid_item_pricing_source(
        update_params,
        template: :edit,
        rebuild_blank_adjustment_row_after_failure: rebuild_blank_adjustment_row_after_failure
      )
      return
    end
    purchase_amounts_changed = receipt_edit_save_change_set(update_params, :edit_save).purchase_amounts_changed?
    if !purchase_amounts_changed && receipt_edit_save_change_set(update_params, :edit_save).payment_reconciliation_changed?
      input = receipt_edit_save_input(update_params)
      @receipt_payment_result = ReceiptAmountService.reconcile_payments(
        purchase_total: @receipt.total_amount,
        receipt_adjustments: input.receipt_adjustments,
        receipt_payments: input.receipt_payments
      )
    end
    @receipt_form_purchase_inputs_changed = receipt_edit_save_change_set(
      update_params,
      :edit_save
    )&.derived_purchase_inputs_changed? == true

    if manual_child_count_limit_exceeded?(update_params)
      render_manual_child_count_limit_exceeded(
        update_params,
        template: :edit,
        rebuild_blank_adjustment_row_after_failure: rebuild_blank_adjustment_row_after_failure
      )
      return
    end

    if manual_amount_limit_exceeded?(update_params, context: :edit_save, source_only: true)
      render_manual_amount_limit_exceeded(
        update_params,
        manual_amount_limit_violations(update_params, context: :edit_save, source_only: true),
        template: :edit,
        rebuild_blank_adjustment_row_after_failure: rebuild_blank_adjustment_row_after_failure
      )
      return
    end

    source_params = update_params
    persistence_params = source_params.deep_dup
    persistence_params["image"] = source_params["image"] if source_params.key?("image")

    if uploaded_receipt_image.present?
      apply_current_image_retention_snapshot!(persistence_params, purge_eligible: true)
    end
    clear_review_flags_for_edited_items!(persistence_params)
    begin
      amount_result = if purchase_amounts_changed
        apply_amount_calculation!(source_params, attributes: persistence_params, context: :edit_save)
      end
    rescue ReceiptAmountService::InvalidItemSourceError, Receipts::Editing::InvalidItemSourceError
      render_invalid_item_pricing_source(
        source_params,
        template: :edit,
        rebuild_blank_adjustment_row_after_failure: rebuild_blank_adjustment_row_after_failure
      )
      return
    end
    if manual_amount_limit_exceeded?(persistence_params, context: :edit_save)
      render_manual_amount_limit_exceeded(
        source_params,
        manual_amount_limit_violations(persistence_params, context: :edit_save),
        template: :edit,
        rebuild_blank_adjustment_row_after_failure: rebuild_blank_adjustment_row_after_failure
      )
      return
    end
    consistency_guard = receipt_edit_save_consistency_guard(persistence_params, amount_result) if amount_result
    if consistency_guard && !consistency_guard.consistent?
      render_manual_amount_consistency_error!(
        source_params,
        rebuild_blank_adjustment_row_after_failure: rebuild_blank_adjustment_row_after_failure
      )
      return
    end

    Receipts::Editing.prepare_update_state!(
      receipt: @receipt,
      attributes: persistence_params,
      review_state_arguments: manual_review_state_arguments(
        persistence_params,
        amount_result,
        consistency_guard: consistency_guard,
        source_permitted: source_params
      )
    )

    items_missing = manual_receipt_items_missing?(source_params, context: :edit_save)
    begin
      result = Receipts::Editing.update_manual(
        receipt: @receipt,
        attributes: persistence_params,
        source_attributes: source_params,
        items_missing: items_missing
      )
    rescue ActiveRecord::StaleObjectError
      render_stale_edit_conflict(submitted_params: source_params)
      return
    end

    @receipt_form_image_reselection_required = !result.saved? && uploaded_receipt_image.present?
    if result.items_missing?
      prepare_manual_receipt_items_missing_error!(source_params)
      build_receipt_adjustment_row_for_render if rebuild_blank_adjustment_row_after_failure
      prepare_receipt_form_presenter
      flash.now[:alert] = @receipt.errors.full_messages
      render :edit, status: :unprocessable_content, formats: :html
      return
    end

    if result.saved?
      purge_receipt_image_if_requested!
      redirect_to @receipt, **temporary_notice_options(t("flash.receipts.update"))
    else
      record_invalid_receipt_upload_security_event(uploaded_receipt_image, @receipt.errors) if uploaded_receipt_image.present?
      build_receipt_adjustment_row_for_render if rebuild_blank_adjustment_row_after_failure
      prepare_receipt_form_presenter
      flash.now[:alert] = @receipt.errors.full_messages
      render :edit, status: :unprocessable_content, formats: :html
    end
  end

  def destroy
    @receipt.destroy
    redirect_to receipts_path, **temporary_notice_options(t("flash.receipts.destroy"))
  end

  private

  def carry_receipt_form_initial_purchase_input_fingerprint
    fingerprint = params[:receipt_form_initial_purchase_input_fingerprint]
    return unless fingerprint.is_a?(String)
    return if fingerprint.bytesize > RECEIPT_FORM_FINGERPRINT_MAX_BYTES

    @receipt_form_initial_purchase_input_fingerprint = fingerprint
  end

  def set_receipt
    @receipt = current_user.receipts.active_for_user.find_by!(public_id: params[:public_id])
  end

  def prepare_receipt_form_presenter(submitted_params: nil)
    prepare_receipt_calculation_context
    submitted_params ||= @receipt_form_submitted_params
    submitted_params = receipt_form_params_with_confirmed_discount_clear_intents(submitted_params)
    submitted_params = receipt_form_params_with_raw_percentage_inputs(submitted_params)
    submitted_params = receipt_form_params_with_raw_item_pricing_inputs(submitted_params)
    @receipt_form_presenter = ReceiptFormPresenter.new(
      receipt: @receipt,
      submitted_params: submitted_params,
      purchase_inputs_changed: @receipt_form_purchase_inputs_changed,
      tax_detail_diagnostic: receipt_form_tax_detail_diagnostic,
      adjustment_tax_detail_evidence_stale: receipt_form_adjustment_tax_detail_evidence_stale?,
      adjustment_absence_confirmed: @receipt_form_adjustment_absence_confirmed,
      invalid_item_source: @receipt_form_invalid_item_source == true,
      calculation_context: @receipt_calculation_context,
      calculation_context_token: @receipt_calculation_context_token,
      calculation_settings_form: @receipt_calculation_settings_form,
      submitted_calculation_settings: receipt_calculation_controls
    )
  end

  def remember_confirmed_discount_clear_submission
    submitted_items = receipt_params.to_h["receipt_items_attributes"]
    return unless submitted_items.respond_to?(:each_value)
    return unless submitted_items.each_value.any? do |item|
      item["clear_item_discount_before_explicit"].to_s == "1"
    end

    @receipt_form_submitted_params = receipt_params.to_h
  end

  def prepare_receipt_calculation_context
    return if defined?(@receipt_calculation_context)

    if request.get? || request.head?
      @receipt_calculation_context = Receipts::CalculationContext.build(user: current_user, receipt: @receipt)
      @receipt_calculation_context_token = @receipt_calculation_context&.token
    else
      token = params[:receipt_calculation_context]
      @receipt_calculation_context_token = token if token.is_a?(String) && token.bytesize <= 4_096
      @receipt_calculation_context = Receipts::CalculationContext.verify(
        token: token,
        user: current_user,
        receipt: @receipt
      )
    end
    @receipt_calculation_settings_form = Receipts::CalculationSettingsForm.new(
      receipt: @receipt,
      context: @receipt_calculation_context,
      existing_purchase_adjustments: purchase_adjustments_present?(@receipt.receipt_adjustments)
    )
  end

  def receipt_calculation_controls
    return @receipt_calculation_controls if defined?(@receipt_calculation_controls)

    raw = params[:receipt_calculation_settings]
    @receipt_calculation_controls = if raw.nil? && !params.key?(:receipt_calculation_settings)
      {}
    elsif raw.is_a?(ActionController::Parameters) && raw.keys.length <= 3
      raw.each_pair.to_h.transform_values do |value|
        value if value.is_a?(String) && value.valid_encoding? && value.bytesize <= 32
      end
    else
      { "calculation_settings" => nil }
    end
  end

  def resolve_receipt_calculation_settings(permitted, context:)
    form = @receipt_calculation_settings_form
    existing_items = @receipt.receipt_items.index_by { |item| item.id.to_s }
    submitted_items = permitted["receipt_items_attributes"] || {}
    submitted_items.each_value do |attributes|
      next if ActiveModel::Type::Boolean.new.cast(attributes["_destroy"])

      item = existing_items[attributes["id"].to_s]
      controls = item_calculation_controls(attributes, item)
      validation = form.resolve_item(item: item, submitted: controls, monetary_change: false)
      return invalid_receipt_calculation_settings unless validation.success?

      if item && item.input_tax_inclusion.nil? && attributes["input_tax_inclusion"] == form.item_value_for(item) &&
         attributes.fetch("pricing_source_kind", item.pricing_source_kind) == item.pricing_source_kind
        attributes.delete("input_tax_inclusion")
      end
    end
    reset_receipt_edit_save_input!
    controls_changed = receipt_calculation_controls.any? { |key, value| value != form.value_for(key) }
    monetary_change = context == :manual || controls_changed ||
      receipt_edit_save_change_set(permitted, context)&.purchase_amounts_changed?
    resolution = form.resolve(
      submitted: receipt_calculation_controls,
      monetary_change: monetary_change,
      purchase_adjustments_present: purchase_adjustments_present?(amount_receipt_adjustments(permitted, context))
    )
    return invalid_receipt_calculation_settings unless resolution.success?
    return true unless monetary_change

    permitted.merge!(resolution.attributes)
    if context == :edit_save
      referenced_ids = submitted_items.each_value.map { |attributes| attributes["id"].to_s }
      existing_items.each do |id, _item|
        next if referenced_ids.include?(id)

        submitted_items["retained_#{id}"] = { "id" => id }
      end
    end
    submitted_items.each_value do |attributes|
      next if ActiveModel::Type::Boolean.new.cast(attributes["_destroy"])

      item = existing_items[attributes["id"].to_s]
      result = form.resolve_item(item: item, submitted: item_calculation_controls(attributes, item), monetary_change: true)
      return invalid_receipt_calculation_settings unless result.success?

      attributes.merge!(result.attributes)
    end
    permitted["receipt_items_attributes"] = submitted_items if submitted_items.present?
    reset_receipt_edit_save_input!
    true
  end

  def item_calculation_controls(attributes, item)
    kind = attributes.fetch("pricing_source_kind", item&.pricing_source_kind)
    field = kind == "reference_quantity_price" ? "reference_price_tax_inclusion" : "input_tax_inclusion"
    attributes.slice("pricing_source_kind", field)
  end

  def invalid_receipt_calculation_settings
    @receipt_calculation_settings_invalid = true
    false
  end

  def purchase_adjustments_present?(adjustments)
    adjustments.any? { |adjustment| ReceiptAmountService.adjustment_effect(adjustment) != "payment_adjustment" }
  end

  def receipt_form_params_with_confirmed_discount_clear_intents(submitted_params)
    rendered = submitted_params.to_h.deep_dup
    submitted_items = rendered["receipt_items_attributes"]
    raw_items = params.dig(:receipt, :receipt_items_attributes)
    return rendered unless submitted_items.respond_to?(:each_pair) && raw_items.respond_to?(:[])

    submitted_items.each_pair do |index, item|
      raw_intent = raw_items.dig(index.to_s, :clear_item_discount_before_explicit) ||
        raw_items.dig(index.to_s, "clear_item_discount_before_explicit")
      item["clear_item_discount_before_explicit"] = "1" if raw_intent.to_s == "1"
    end

    rendered
  end

  def carry_receipt_form_raw_percentage_inputs
    submitted = receipt_params.to_h
    @receipt_form_raw_percentage_inputs = submitted.slice("tax_rate")

    {
      "receipt_items_attributes" => [ %w[tax_rate discount_rate], method(:receipt_item_meaningful_input?) ],
      "receipt_adjustments_attributes" => [ %w[tax_rate], method(:receipt_adjustment_meaningful_input?) ]
    }.each do |collection_key, (percentage_fields, meaningful)|
      rows = submitted[collection_key]
      next unless rows.respond_to?(:each_pair)

      percentage_rows = rows.each_with_object({}) do |(index, row), result|
        if row["id"].blank?
          next if ActiveModel::Type::Boolean.new.cast(row["_destroy"])
          next unless meaningful.call(row)
        end

        values = row.slice("id", *percentage_fields)
        result[index.to_s] = values if percentage_fields.any? { |field| row.key?(field) }
      end
      @receipt_form_raw_percentage_inputs[collection_key] = percentage_rows if percentage_rows.present?
    end
  end

  def receipt_form_params_with_raw_percentage_inputs(submitted_params)
    rendered = submitted_params.to_h.deep_dup
    raw = @receipt_form_raw_percentage_inputs
    return rendered if raw.blank?

    rendered["tax_rate"] = raw["tax_rate"] if raw.key?("tax_rate")
    %w[receipt_items_attributes receipt_adjustments_attributes].each do |collection_key|
      rows = raw[collection_key]
      next unless rows.respond_to?(:each_pair)

      rendered[collection_key] ||= {}
      rows.each_pair do |index, values|
        rendered[collection_key][index.to_s] ||= {}
        rendered[collection_key][index.to_s].merge!(values)
      end
    end

    rendered
  end

  def carry_receipt_form_raw_item_pricing_inputs
    submitted_rows = receipt_params.to_h["receipt_items_attributes"]
    return unless submitted_rows.respond_to?(:each_pair)

    @receipt_form_raw_item_pricing_inputs = submitted_rows.each_with_object({}) do |(index, row), result|
      next if row["id"].present?
      next if ActiveModel::Type::Boolean.new.cast(row["_destroy"])
      next if row["pricing_source_kind"].blank?
      next unless receipt_item_meaningful_input?(row)

      values = row.slice(
        "price",
        "quantity",
        "quantity_unit_code",
        "pricing_source_kind",
        "reference_price_amount",
        "reference_quantity",
        "reference_quantity_unit_code",
        "quantity_unit_raw",
        "reference_quantity_unit_raw",
        "reference_price_tax_inclusion",
        "original_line_total",
        "line_total"
      )
      result[index.to_s] = values if values.present?
    end
  end

  def receipt_form_params_with_raw_item_pricing_inputs(submitted_params)
    rendered = submitted_params.to_h.deep_dup
    rows = @receipt_form_raw_item_pricing_inputs
    return rendered unless rows.respond_to?(:each_pair)

    rendered["receipt_items_attributes"] ||= {}
    rows.each_pair do |index, values|
      rendered["receipt_items_attributes"][index.to_s] ||= {}
      rendered["receipt_items_attributes"][index.to_s].merge!(values)
    end

    rendered
  end

  def receipt_form_adjustment_tax_detail_evidence_stale?
    @receipt_form_adjustment_tax_detail_evidence_stale == true
  end

  def receipt_form_tax_detail_diagnostic
    @receipt_form_tax_detail_diagnostic ||= Receipts::TaxDetailDiagnosticQuery.call(receipt: @receipt)
  end

  def prepare_upload_page_presenter
    @upload_page_presenter = Receipts::UploadPagePresenter.new(
      user: current_user,
      ocr_state: @ocr_state,
      ai_state: @ai_state
    )
  end

  def prepare_receipt_index_query(scope)
    @receipt_index_query = Receipts::IndexQuery.call(
      scope: scope,
      query: @query,
      sort: params[:sort],
      per_page: params[:per_page]
    )
    @sort = @receipt_index_query.sort
    @per_page = @receipt_index_query.per_page
    @receipt_index_params = @receipt_index_query.sanitized_params
    @receipt_search_hidden_fields = @receipt_index_params.except(:q)
  end

  def assign_receipt_index_count_summary
    total_count = @pagy.count
    offset = (@pagy.page - 1) * @per_page

    @receipt_index_count_summary = {
      total: total_count,
      start: total_count.zero? ? 0 : offset + 1,
      finish: [ offset + @receipts.size, total_count ].min
    }
  end

  def preload_receipt_index_associations
    return if @receipts.blank?

    ActiveRecord::Associations::Preloader.new(
      records: @receipts,
      associations: :receipt_analysis_runs
    ).call
  end

  def block_processing_receipt
    return unless @receipt.processing?

    redirect_to receipts_path, flash: { warning: t("flash.receipts.processing") }
  end

  def set_external_service_states
    @ocr_state = ExternalServices.snapshot(:ocr)
    @ai_state = ExternalServices.snapshot(:ai)
  end

  def temporary_notice_options(message)
    return {} unless current_user&.push_notification_enabled?

    { notice: message }
  end

  def redirect_to_canonical_receipts_page_if_needed
    return false unless @pagy.count.positive?

    page_key = @pagy.options.fetch(:page_key, "page").to_s
    requested_page = params[page_key]
    return false if requested_page.blank?

    canonical_page = canonical_receipts_page(requested_page)
    return false if canonical_page.blank?

    redirect_to receipts_path(@receipt_index_query.pagination_params.merge(page_key => canonical_page))
    true
  end

  def canonical_receipts_page(requested_page)
    requested_page_number = Integer(requested_page, exception: false)
    return 1 if requested_page_number.blank? || requested_page_number < 1
    return @pagy.last if @pagy.page > @pagy.last

    nil
  end

  def batch_upload_requested?
    uploaded_receipt_images.any?
  end

  def uploaded_receipt_images
    Array(params.dig(:receipt, :images)).compact_blank
  end

  def uploaded_receipt_image
    params.dig(:receipt, :image)
  end

  def handle_batch_upload
    result = Receipts::Uploads.batch(
      user: current_user,
      files: uploaded_receipt_images,
      operation: @registration_operation
    )
    @receipt = current_user.receipts.new

    if result.success?
      notice_message =
        if result.count == 1
          t("flash.receipts.enqueued")
        else
          t("flash.receipts.batch_enqueued", count: result.count)
        end

      redirect_to receipts_path, **temporary_notice_options(notice_message)
    elsif result.created_receipts.present?
      redirect_to receipts_path, alert: result.errors.to_sentence
    else
      record_invalid_batch_upload_security_events(uploaded_receipt_images, result.errors)
      Rails.logger.warn(
        "[ReceiptBatchUpload] failed user_id=#{current_user.id} errors=#{result.errors.join(', ')}"
      )
      flash.now[:alert] = result.errors
      render :new_upload, status: :unprocessable_content, formats: :html
    end
  end

  def existing_receipt_image_blob
    @receipt.image.blob if @receipt&.image&.attached?
  end

  def storage_quota_exceeded_for?(uploaded_file, excluding_blob: nil)
    uploaded_file.present? &&
      (
        !current_user.storage_can_add?(uploaded_file.size, excluding_blob: excluding_blob) ||
        !Storage.global_quota_can_add?(uploaded_file.size)
      )
  end

  def storage_quota_exceeded_message_for(uploaded_file, excluding_blob: nil)
    if uploaded_file.present? &&
       !Storage.global_quota_can_add?(uploaded_file.size)
      t("flash.storage.global_hard_stop")
    else
      t("flash.storage.quota_exceeded")
    end
  end

  def record_invalid_receipt_upload_security_event(file, errors)
    return unless file.present?
    return unless receipt_image_security_event_reason(errors)

    SecurityEvents.record_invalid_upload!(
      request: request,
      actor_user: current_user,
      file: file,
      reason: receipt_image_security_event_reason(errors)
    )
  end

  def record_invalid_batch_upload_security_events(files, errors)
    reason = batch_upload_security_event_reason(errors)
    return if reason.blank?

    files.first(5).each do |file|
      SecurityEvents.record_invalid_upload!(
        request: request,
        actor_user: current_user,
        file: file,
        reason: reason,
        metadata: { batch_upload: true }
      )
    end
  end

  def receipt_image_security_event_reason(errors)
    return "invalid_content_type" if errors.of_kind?(:image, :invalid_content_type)
    return "unreadable_image" if errors.of_kind?(:image, :unreadable_image)
    return "image_pixel_limit_exceeded" if errors.of_kind?(:image, :image_pixel_limit_exceeded)
    return "file_too_large" if errors.of_kind?(:image, :file_too_large)
    return "image_too_small" if errors.of_kind?(:image, :image_too_small)
    "image_too_large" if errors.of_kind?(:image, :image_too_large)
  end

  def batch_upload_security_event_reason(errors)
    messages = Array(errors).join(" ")
    return "invalid_content_type" if messages.include?(I18n.t("activerecord.errors.models.receipt.attributes.image.invalid_content_type"))
    return "unreadable_image" if messages.include?(I18n.t("activerecord.errors.models.receipt.attributes.image.unreadable_image"))
    return "image_pixel_limit_exceeded" if messages.include?(I18n.t("activerecord.errors.models.receipt.attributes.image.image_pixel_limit_exceeded"))
    return "file_too_large" if messages.include?(receipt_image_error_message(:file_too_large))
    return "image_too_small" if messages.include?(receipt_image_error_message(:image_too_small))
    "image_too_large" if messages.include?(receipt_image_error_message(:image_too_large))
  end

  def receipt_image_error_message(code)
    case code
    when :file_too_large
      I18n.t(
        "activerecord.errors.models.receipt.attributes.image.file_too_large",
        max_size: ActiveSupport::NumberHelper.number_to_human_size(Receipt.image_max_file_size)
      )
    when :image_too_small
      I18n.t(
        "activerecord.errors.models.receipt.attributes.image.image_too_small",
        min_dimension: Receipt.image_min_dimension
      )
    when :image_too_large
      I18n.t(
        "activerecord.errors.models.receipt.attributes.image.image_too_large",
        max_dimension: Receipt.image_max_dimension
      )
    end
  end

  def render_upload_usage_limit_exceeded
    @receipt = current_user.receipts.new
    flash.now[:alert] = t("flash.usage_limits.uploads_exceeded")
    render :new_upload, status: :unprocessable_content, formats: :html
  end

  def render_manual_receipt_usage_limit_exceeded(rebuild_blank_item_row_after_failure:, rebuild_blank_adjustment_row_after_failure:)
    build_receipt_item_row_for_render if rebuild_blank_item_row_after_failure && @receipt.receipt_items.empty?
    build_receipt_adjustment_row_for_render if rebuild_blank_adjustment_row_after_failure
    prepare_receipt_form_presenter
    flash.now[:alert] = t("flash.usage_limits.manual_receipts_exceeded")
    render :new, status: :unprocessable_content, formats: :html
  end

  def render_manual_child_count_limit_exceeded(permitted, template:, rebuild_blank_item_row_after_failure: false, rebuild_blank_adjustment_row_after_failure: false)
    violations = manual_child_count_limit_violations(permitted)
    @receipt.assign_attributes(permitted)
    add_manual_child_count_limit_errors!(violations)
    build_receipt_item_row_for_render if rebuild_blank_item_row_after_failure && @receipt.receipt_items.empty?
    build_receipt_adjustment_row_for_render if rebuild_blank_adjustment_row_after_failure
    prepare_receipt_form_presenter
    flash.now[:alert] = @receipt.errors.full_messages
    render template, status: :unprocessable_content, formats: :html
  end

  def render_manual_amount_limit_exceeded(permitted, violations, template:, rebuild_blank_item_row_after_failure: false, rebuild_blank_adjustment_row_after_failure: false)
    @receipt.assign_attributes(permitted)
    add_manual_amount_limit_errors!(violations)
    build_receipt_item_row_for_render if rebuild_blank_item_row_after_failure && @receipt.receipt_items.empty?
    build_receipt_adjustment_row_for_render if rebuild_blank_adjustment_row_after_failure
    prepare_receipt_form_presenter
    flash.now[:alert] = @receipt.errors.full_messages
    render template, status: :unprocessable_content, formats: :html
  end

  def render_invalid_numeric_input(template:, rebuild_blank_item_row_after_failure: false, rebuild_blank_adjustment_row_after_failure: false)
    submitted_params = receipt_params.to_h
    if @receipt.persisted?
      @receipt_form_purchase_inputs_changed = Receipts::EditForm.purchase_inputs_changed?(
        receipt: @receipt,
        attributes: submitted_params
      )
    end
    @receipt.errors.add(:base, t("receipts.form.errors.invalid_numeric_input"))
    if rebuild_blank_item_row_after_failure && @receipt.receipt_items.empty? && submitted_params["receipt_items_attributes"].blank?
      build_receipt_item_row_for_render
    end
    if rebuild_blank_adjustment_row_after_failure && submitted_params["receipt_adjustments_attributes"].blank?
      build_receipt_adjustment_row_for_render
    end
    prepare_receipt_form_presenter(submitted_params: submitted_params)
    flash.now[:alert] = @receipt.errors.full_messages
    render template, status: :unprocessable_content, formats: :html
  end

  def render_nested_child_conflict(submitted_params:, rebuild_blank_adjustment_row_after_failure: false)
    @receipt.errors.add(:base, t("receipts.form.errors.nested_child_conflict"))
    build_receipt_adjustment_row_for_render if rebuild_blank_adjustment_row_after_failure
    prepare_receipt_form_presenter(submitted_params: submitted_params)
    flash.now[:alert] = @receipt.errors.full_messages
    render :edit, status: :unprocessable_content, formats: :html
  end

  def stale_edit_submission?(permitted)
    return true unless permitted.key?("lock_version")

    Integer(permitted["lock_version"].to_s, 10) != @receipt.lock_version
  rescue ArgumentError, TypeError
    true
  end

  def render_stale_edit_conflict(submitted_params: nil)
    @receipt.reload
    @receipt_form_tax_detail_diagnostic = nil
    @receipt_form_adjustment_absence_confirmed = false
    @receipt.errors.add(:base, t("receipts.form.errors.stale_edit"))
    prepare_receipt_form_presenter(submitted_params: @receipt_form_submitted_params || submitted_params)
    flash.now[:alert] = @receipt.errors.full_messages
    render :edit, status: :unprocessable_content, formats: :html
  end

  def render_manual_amount_consistency_error!(permitted, template: :edit, rebuild_blank_adjustment_row_after_failure: false)
    @receipt.assign_attributes(permitted)
    @receipt.errors.add(:base, t("receipts.form.errors.amount_consistency_failed"))
    build_receipt_adjustment_row_for_render if rebuild_blank_adjustment_row_after_failure
    prepare_receipt_form_presenter
    flash.now[:alert] = @receipt.errors.full_messages
    render template, status: :unprocessable_content, formats: :html
  end

  def render_invalid_item_pricing_source(permitted, template:, rebuild_blank_item_row_after_failure: false, rebuild_blank_adjustment_row_after_failure: false)
    @receipt_form_invalid_item_source = true
    error_key = @receipt_calculation_settings_invalid ? "invalid_calculation_settings" : "invalid_item_pricing_source"
    @receipt.errors.add(:base, t("receipts.form.errors.#{error_key}"))
    build_receipt_item_row_for_render if rebuild_blank_item_row_after_failure && @receipt.receipt_items.empty?
    build_receipt_adjustment_row_for_render if rebuild_blank_adjustment_row_after_failure
    prepare_receipt_form_presenter(submitted_params: permitted)
    flash.now[:alert] = @receipt.errors.full_messages
    render template, status: :unprocessable_content, formats: :html
  end

  def receipt_params
    params.require(:receipt).permit(
      :store_name,
      :purchased_on,
      :purchased_time,
      :total_amount,
      :subtotal_amount,
      :tax_amount,
      :tax_rate,
      :payment_method,
      :memo,
      :lock_version,
      :image,
      :remove_image,
      :store_address,
      :store_phone_number,
      # NOTE: purchased_at は purchased_on / purchased_time に分けて編集する。
      # 以下は保存済みだが、一般ユーザー編集フォームには未開放の項目。
      # :tip_amount,
      # :country_region,
      # :receipt_type,
      # :currency_code,
      # :store_address_components,
      receipt_items_attributes: [
        :id,
        :confirmed_name,
        :category,
        :price,
        :quantity,
        :quantity_unit_code,
        :pricing_source_kind,
        :reference_price_amount,
        :reference_quantity,
        :reference_quantity_unit_code,
        :quantity_unit_raw,
        :reference_quantity_unit_raw,
        :reference_price_tax_inclusion,
        :input_tax_inclusion,
        :clear_item_discount_before_explicit,
        # ProductCode は保存/permit済みだが、UI入力欄はまだ出していない。
        :product_code,
        :tax_rate,
        :discount_rate,
        :discount_rate_input_contract,
        :original_line_total,
        :line_total,
        :position_index,
        :_destroy
      ],
      receipt_adjustments_attributes: [
        :id,
        :kind,
        :label,
        :amount,
        :sign,
        :tax_rate,
        :position_index,
        :_destroy
      ],
      receipt_payments_attributes: [
        :id,
        :method,
        :amount,
        :_destroy
      ]
      # receipt_tax_details は表示/金額計算に使い、ユーザー入力ではなく再計算結果として保存する。
      # 以下は将来 nested attributes で直接編集する場合の候補。
      # receipt_tax_details_attributes: [
      #   :id,
      #   :description,
      #   :amount,
      #   :rate,
      #   :net_amount,
      #   :_destroy
      # ]
    )
  end

  def normalized_receipt_params
    reset_receipt_edit_save_input!
    validate_receipt_item_tax_controls!
    form_class = @receipt.persisted? ? Receipts::EditForm : Receipts::ManualEntryForm
    permitted = form_class.call(receipt: @receipt, attributes: receipt_params.to_h)
    permitted.delete("remove_image")
    prune_blank_new_receipt_items!(permitted)
    prune_blank_new_receipt_adjustments!(permitted)
    prune_blank_new_receipt_payments!(permitted)

    ActionController::Parameters.new(permitted).permit!
  end

  def validate_receipt_item_tax_controls!
    items = params.dig(:receipt, :receipt_items_attributes)
    return unless items.respond_to?(:each_value)

    existing_items = @receipt.receipt_items.index_by { |item| item.id.to_s }
    items.each_value do |item|
      next unless item.respond_to?(:key?)

      kind = item.fetch("pricing_source_kind", existing_items[item["id"].to_s]&.pricing_source_kind)
      active_field = kind == "reference_quantity_price" ? "reference_price_tax_inclusion" : "input_tax_inclusion"
      %w[input_tax_inclusion reference_price_tax_inclusion].each do |field|
        next unless item.key?(field)
        next if field != active_field && (item[field].nil? || item[field] == "")
        next if item[field].is_a?(String) && ReceiptCalculationSettings::TAX_INCLUSIONS.include?(item[field])

        raise Receipts::Editing::InvalidItemSourceError, "Invalid item tax inclusion"
      end
    end
  end

  def manual_child_count_limit_exceeded?(permitted)
    manual_child_count_limit_violations(permitted).any?
  end

  def manual_amount_limit_exceeded?(permitted, context:, source_only: false)
    manual_amount_limit_violations(permitted, context: context, source_only: source_only).any?
  end

  def manual_amount_limit_violations(permitted, context:, source_only: false)
    ReceiptAmountService.violations_for(
      receipt: amount_receipt(permitted, context, clear_amounts: false),
      receipt_items: amount_receipt_items(permitted, context),
      receipt_adjustments: amount_receipt_adjustments(permitted, context),
      receipt_payments: amount_receipt_payments(permitted, context),
      receipt_tax_details: amount_receipt_tax_details_for_limit(permitted, context),
      source_only: source_only
    )
  end

  def manual_child_count_limit_violations(permitted)
    [
      manual_child_count_limit_violation(
        permitted,
        attributes_key: "receipt_items_attributes",
        association_name: :receipt_items,
        error_attribute: :receipt_items,
        limit: @receipt.receipt_items_limit
      ),
      manual_child_count_limit_violation(
        permitted,
        attributes_key: "receipt_adjustments_attributes",
        association_name: :receipt_adjustments,
        error_attribute: :receipt_adjustments,
        limit: ReceiptAdjustment.per_receipt_limit
      ),
      manual_child_count_limit_violation(
        permitted,
        attributes_key: "receipt_payments_attributes",
        association_name: :receipt_payments,
        error_attribute: :receipt_payments,
        limit: ReceiptPayment.per_receipt_limit
      ),
      manual_child_count_limit_violation(
        permitted,
        attributes_key: "receipt_tax_details_attributes",
        association_name: :receipt_tax_details,
        error_attribute: :receipt_tax_details,
        limit: ReceiptTaxDetail.per_receipt_limit
      )
    ].compact
  end

  def manual_child_count_limit_violation(permitted, attributes_key:, association_name:, error_attribute:, limit:)
    attributes = manual_child_attributes_for_limit(permitted, attributes_key)
    count = manual_child_count_after_submit(attributes, association_name)
    return if count <= limit

    { attribute: error_attribute, count: count, limit: limit }
  end

  def manual_child_attributes_for_limit(permitted, attributes_key)
    permitted_attributes = permitted[attributes_key]
    return permitted_attributes if permitted_attributes.present?

    params.dig(:receipt, attributes_key)
  end

  def manual_child_count_after_submit(attributes, association_name)
    submitted = manual_child_attribute_values(attributes)
    return @receipt.public_send(association_name).count if submitted.blank? && @receipt.persisted?
    return submitted.count { |attrs| !manual_child_marked_for_destruction?(attrs) } unless @receipt.persisted?

    current_count = @receipt.public_send(association_name).count
    destroyed_existing_ids = submitted.filter_map do |attrs|
      attrs["id"].to_s if attrs["id"].present? && manual_child_marked_for_destruction?(attrs)
    end.uniq
    new_count = submitted.count do |attrs|
      attrs["id"].blank? && !manual_child_marked_for_destruction?(attrs)
    end

    current_count - destroyed_existing_ids.size + new_count
  end

  def manual_child_attribute_values(attributes)
    case attributes
    when ActionController::Parameters
      attributes.to_unsafe_h.values
    when Hash
      attributes.values
    when Array
      attributes
    else
      []
    end.map { |attrs| attrs.respond_to?(:with_indifferent_access) ? attrs.with_indifferent_access : {}.with_indifferent_access }
  end

  def manual_child_marked_for_destruction?(attrs)
    ActiveModel::Type::Boolean.new.cast(attrs["_destroy"])
  end

  def add_manual_child_count_limit_errors!(violations)
    violations.each do |violation|
      @receipt.errors.add(
        violation.fetch(:attribute),
        :too_many,
        count: violation.fetch(:count),
        limit: violation.fetch(:limit)
      )
    end
  end

  def add_manual_amount_limit_errors!(violations)
    violations.each do |violation|
      @receipt.errors.add(
        :base,
        t(
          "receipts.form.errors.amount_limit_exceeded",
          resource: violation.fetch(:resource),
          field: violation.fetch(:field),
          limit: violation.fetch(:limit),
          actual_value: violation.fetch(:actual_value)
        )
      )
    end
  end

  def remove_image_requested?
    ActiveModel::Type::Boolean.new.cast(params.dig(:receipt, :remove_image))
  end

  def purge_receipt_image_if_requested!
    return unless remove_image_requested?
    return if uploaded_receipt_image.present?
    return unless @receipt.image.attached?

    Storage.purge_attachment(@receipt.image)
    @receipt.mark_image_purged!(reason: Receipt::IMAGE_PURGED_REASON_MANUAL_DELETE)
  end

  def apply_current_image_retention_snapshot!(attributes, purge_eligible:)
    keep_image = current_user.effective_keep_receipt_images

    attributes["keep_image"] = keep_image
    attributes["image_purge_eligible_at"] = !keep_image && purge_eligible ? Time.current : nil
    attributes["image_purged_at"] = nil
    attributes["image_purged_reason"] = nil
  end

  def prune_blank_new_receipt_items!(permitted)
    items_attributes = permitted["receipt_items_attributes"]
    return if items_attributes.blank?

    items_attributes.delete_if do |_index, item_attributes|
      blank_new_receipt_item_attributes?(item_attributes)
    end

    permitted.delete("receipt_items_attributes") if items_attributes.empty?
  end

  def prune_blank_new_receipt_adjustments!(permitted)
    adjustments_attributes = permitted["receipt_adjustments_attributes"]
    return if adjustments_attributes.blank?

    adjustments_attributes.delete_if do |_index, adjustment_attributes|
      blank_new_receipt_adjustment_attributes?(adjustment_attributes)
    end

    permitted.delete("receipt_adjustments_attributes") if adjustments_attributes.empty?
  end

  def prune_blank_new_receipt_payments!(permitted)
    payments_attributes = permitted["receipt_payments_attributes"]
    return if payments_attributes.blank?

    payments_attributes.delete_if do |_index, payment_attributes|
      blank_new_receipt_payment_attributes?(payment_attributes)
    end

    permitted.delete("receipt_payments_attributes") if payments_attributes.empty?
  end

  def blank_new_receipt_item_attributes?(item_attributes)
    return false if item_attributes["id"].present?
    return false if ActiveModel::Type::Boolean.new.cast(item_attributes["_destroy"])

    !receipt_item_meaningful_input?(item_attributes)
  end

  def receipt_item_meaningful_input?(item_attributes)
    return true if %w[confirmed_name category product_code].any? { |field| item_attributes[field].present? }
    return true if ITEM_PRICING_DETAIL_INPUT_FIELDS.any? { |field| numeric_input_present?(item_attributes[field]) }
    return true if Array(item_attributes["review_reasons"]).reject(&:blank?).present?
    return true if numeric_input_present?(item_attributes["price"])
    if item_attributes["pricing_source_kind"] == "explicit_line_total"
      return numeric_input_present?(item_attributes["original_line_total"])
    end
    return true if positive_numeric_input?(item_attributes["line_total"])
    return true if positive_numeric_input?(item_attributes["tax_rate"])
    return true if positive_numeric_input?(item_attributes["discount_rate"])

    false
  end

  def blank_new_receipt_adjustment_attributes?(adjustment_attributes)
    return false if adjustment_attributes["id"].present?
    return false if ActiveModel::Type::Boolean.new.cast(adjustment_attributes["_destroy"])

    !receipt_adjustment_meaningful_input?(adjustment_attributes)
  end

  def blank_new_receipt_payment_attributes?(payment_attributes)
    return false if payment_attributes["id"].present?
    return false if ActiveModel::Type::Boolean.new.cast(payment_attributes["_destroy"])

    payment_attributes["method"].blank? && !numeric_input_present?(payment_attributes["amount"])
  end

  def receipt_adjustment_meaningful_input?(adjustment_attributes)
    return true if adjustment_attributes["label"].present?
    return true if numeric_input_present?(adjustment_attributes["amount"])
    return true if positive_numeric_input?(adjustment_attributes["tax_rate"])

    false
  end

  def numeric_input_present?(value)
    !value.nil? && value.to_s.strip != ""
  end

  def positive_numeric_input?(value)
    return false unless numeric_input_present?(value)

    BigDecimal(value.to_s).positive?
  rescue ArgumentError
    false
  end

  def blank_new_receipt_item_rows_submitted?
    item_attribute_values = submitted_receipt_item_attribute_values
    return false if item_attribute_values.blank?

    item_attribute_values.all? do |item_attributes|
      next false unless item_attributes.respond_to?(:stringify_keys)

      blank_new_receipt_item_attributes?(item_attributes.stringify_keys)
    end
  end

  def blank_new_receipt_adjustment_rows_submitted?
    adjustment_attribute_values = submitted_receipt_adjustment_attribute_values
    return false if adjustment_attribute_values.blank?

    adjustment_attribute_values.all? do |adjustment_attributes|
      next false unless adjustment_attributes.respond_to?(:stringify_keys)

      blank_new_receipt_adjustment_attributes?(adjustment_attributes.stringify_keys)
    end
  end

  def submitted_receipt_item_attribute_values
    items_attributes = params.dig(:receipt, :receipt_items_attributes)
    return [] if items_attributes.blank?

    values =
      if items_attributes.respond_to?(:values)
        items_attributes.values
      else
        Array(items_attributes)
      end

    values.map do |item_attributes|
      if item_attributes.respond_to?(:to_unsafe_h)
        item_attributes.to_unsafe_h
      elsif item_attributes.respond_to?(:to_h)
        item_attributes.to_h
      else
        item_attributes
      end
    end
  end

  def submitted_receipt_adjustment_attribute_values
    adjustments_attributes = params.dig(:receipt, :receipt_adjustments_attributes)
    return [] if adjustments_attributes.blank?

    values =
      if adjustments_attributes.respond_to?(:values)
        adjustments_attributes.values
      else
        Array(adjustments_attributes)
      end

    values.map do |adjustment_attributes|
      if adjustment_attributes.respond_to?(:to_unsafe_h)
        adjustment_attributes.to_unsafe_h
      elsif adjustment_attributes.respond_to?(:to_h)
        adjustment_attributes.to_h
      else
        adjustment_attributes
      end
    end
  end

  def replace_manual_amount_errors!(permitted)
    return unless permitted["total_amount"].blank?
    return if @receipt.errors[:total_amount].blank?

    @receipt.errors.delete(:total_amount)
    @receipt.errors.add(:base, manual_amount_error_message(permitted))
  end

  def manual_amount_error_message(permitted)
    context = @receipt.persisted? ? :edit_save : :manual

    if amount_receipt_items(permitted, context).empty?
      t("receipts.form.errors.items_required")
    else
      t("receipts.form.errors.item_amount_required")
    end
  end

  def build_receipt_item_row_for_render
    @receipt.receipt_items.build
  end

  def build_receipt_adjustment_row_for_render
    @receipt.receipt_adjustments.build(kind: "delivery_fee", sign: "surcharge", source: "manual")
  end

  def manual_receipt_items_missing?(permitted, context:)
    if context == :edit_save && permitted["receipt_items_attributes"].blank?
      return false
    end

    amount_receipt_items(permitted, context).empty?
  end

  def prepare_manual_receipt_items_missing_error!(permitted)
    @receipt.valid?
    replace_manual_amount_errors!(permitted)
    add_manual_receipt_items_error!
  end

  def add_manual_receipt_items_error!
    message = t("receipts.form.errors.items_required")
    return if @receipt.errors.full_messages.include?(message)

    @receipt.errors.add(:base, message)
  end

  def apply_amount_calculation!(permitted, attributes: permitted, context:)
    change_set = receipt_edit_save_change_set(permitted, context)
    @receipt_form_purchase_inputs_changed = change_set&.derived_purchase_inputs_changed? == true
    clear_amounts = clear_amounts_for_deleted_receipt_items?(permitted, context) ||
      change_set&.item_amounts_changed || change_set&.purchase_adjustments_changed ||
      (change_set&.calculation_settings_changed && item_amount_sources_present?(permitted, context))
    receipt_tax_details = clear_amounts ? [] : amount_receipt_tax_details(context)
    result = calculate_receipt_amounts(permitted, context, clear_amounts, receipt_tax_details)
    tax_details_recalculated = false
    if recalculate_tax_details_after_manual_item_update?(permitted, result, clear_amounts)
      result = calculate_receipt_amounts(permitted, context, clear_amounts, [])
      tax_details_recalculated = true
    end
    @receipt_form_adjustment_tax_detail_evidence_stale = tax_details_recalculated

    Receipts::Editing.apply_amount_result!(
      receipt: @receipt,
      attributes: attributes,
      amount_result: result,
      context: context,
      change_set: change_set,
      tax_details_recalculated: tax_details_recalculated
    )
    reset_receipt_edit_save_input! if attributes.equal?(permitted)
    result
  end

  def item_amount_sources_present?(permitted, context)
    amount_receipt_items(permitted, context).any? do |item|
      %w[pricing_source_kind price line_total].any? { |field| item[field].present? || item[field.to_sym].present? }
    end
  end

  def calculate_receipt_amounts(permitted, context, clear_amounts, receipt_tax_details)
    ReceiptAmountService.call(
      receipt: amount_receipt(permitted, context, clear_amounts: clear_amounts),
      receipt_items: amount_receipt_items(permitted, context),
      receipt_tax_details: receipt_tax_details,
      receipt_adjustments: amount_receipt_adjustments(permitted, context),
      receipt_payments: amount_receipt_payments(permitted, context),
      context: context
    )
  end

  def recalculate_tax_details_after_manual_item_update?(permitted, result, clear_amounts)
    return false if clear_amounts
    return false if permitted["receipt_items_attributes"].blank?

    Array(result[:blocking_inconsistencies]).map(&:to_sym).include?(:tax_detail_mismatch)
  end


  def manual_review_state_arguments(permitted, amount_result, consistency_guard: nil, source_permitted: permitted)
    return unless manual_review_state_rebuild_target?(permitted)

    {
      amount_result: amount_result,
      payment_result: @receipt_payment_result,
      consistency_review_reasons: consistency_guard&.review_reasons,
      child_review_remaining: manual_update_child_review_remaining?(permitted),
      nested_amount_inputs_submitted: amount_result.present?,
      item_inputs_submitted: item_inputs_submitted?,
      adjustment_absence_confirmed: @receipt_form_adjustment_absence_confirmed == true
    }
  end

  def manual_review_state_rebuild_target?(permitted)
    submitted = params[:receipt]
    return false unless submitted.respond_to?(:key?)
    return true if @receipt.failed? || @receipt.has_processing_error?

    rebuild_requested =
      @receipt_form_adjustment_absence_confirmed == true ||
      manual_review_state_rebuild_keys.any? { |key| submitted.key?(key) }
    return false unless rebuild_requested

    @receipt.completed? || @receipt.review_needed?
  end

  def receipt_form_adjustment_absence_confirmed?
    params[:receipt_form_adjustment_absence_confirmed] == "1"
  end

  def manual_review_state_rebuild_keys
    %w[
      store_name
      purchased_on
      purchased_time
      payment_method
      store_address
      store_phone_number
      total_amount
      subtotal_amount
      tax_amount
      tax_rate
      receipt_items_attributes
      receipt_adjustments_attributes
      receipt_payments_attributes
    ]
  end

  def manual_update_blocking_review_reasons(amount_result)
    reasons =
      if amount_result.respond_to?(:key?) && amount_result.key?(:review_reasons)
        amount_result[:review_reasons]
      elsif amount_result.respond_to?(:key?) && amount_result.key?(:blocking_inconsistencies)
        amount_result[:blocking_inconsistencies]
      else
        amount_result[:inconsistencies]
      end

    ReviewReasons.review_reasons_for_user(reasons)
  end

  def manual_update_item_review_remaining?(permitted)
    manual_update_item_review_states(permitted).any? do |state|
      state[:needs_review] || ReviewReasons.blocking_reasons_for_user(state[:review_reasons]).any?
    end
  end

  def manual_update_child_review_remaining?(permitted)
    manual_update_item_review_remaining?(permitted) || manual_update_adjustment_review_remaining?(permitted)
  end

  def manual_update_adjustment_review_remaining?(permitted)
    receipt_edit_save_input(permitted).receipt_adjustments.any? do |adjustment|
      ActiveModel::Type::Boolean.new.cast(adjustment["needs_review"]) ||
        ReviewReasons.review_reasons_for_user(adjustment["review_reasons"]).present?
    end
  end

  def manual_amount_inputs_submitted?(permitted)
    receipt_edit_save_change_set(permitted, :edit_save)&.amount_inputs_submitted? == true
  end

  def item_inputs_submitted?
    submitted = params[:receipt]
    submitted.respond_to?(:key?) && submitted.key?("receipt_items_attributes")
  end

  def manual_update_item_review_states(permitted)
    states = @receipt.receipt_items.each_with_object({}) do |item, result|
      result[item.id.to_s] = {
        needs_review: item.needs_review?,
        review_reasons: Array(item.review_reasons).map(&:to_s)
      }
    end

    items_attributes = permitted["receipt_items_attributes"]
    return states.values if items_attributes.blank?

    items_attributes.each_with_index do |(_param_key, item_attributes), index|
      item_id = item_attributes["id"].to_s

      if ActiveModel::Type::Boolean.new.cast(item_attributes["_destroy"])
        states.delete(item_id) if item_id.present?
        next
      end

      state_key = item_id.presence || "new_#{index}"
      existing_state = states[state_key] || { needs_review: false, review_reasons: [] }
      states[state_key] = {
        needs_review: manual_update_item_needs_review?(item_attributes, existing_state),
        review_reasons: manual_update_item_review_reasons(item_attributes, existing_state)
      }
    end

    states.values
  end

  def manual_update_item_needs_review?(item_attributes, existing_state)
    if item_review_recalculated_by_server?(item_attributes)
      return ActiveModel::Type::Boolean.new.cast(item_attributes["needs_review"])
    end

    existing_state[:needs_review]
  end

  def manual_update_item_review_reasons(item_attributes, existing_state)
    if item_review_recalculated_by_server?(item_attributes)
      return ReviewReasons.review_reasons_for_user(item_attributes["review_reasons"])
    end

    existing_state[:review_reasons]
  end

  def item_review_recalculated_by_server?(item_attributes)
    item_attributes.key?("needs_review") && item_attributes.key?("review_reasons")
  end

  def amount_receipt_items(permitted, context)
    if context == :edit_save && @receipt&.persisted?
      return receipt_edit_save_input(permitted).receipt_items
    end

    items_attributes = permitted["receipt_items_attributes"]
    return [] if items_attributes.blank?

    items_attributes.values.reject do |item_attributes|
      ActiveModel::Type::Boolean.new.cast(item_attributes["_destroy"])
    end
  end

  def amount_receipt_adjustments(permitted, context)
    if context == :edit_save && @receipt&.persisted?
      return receipt_edit_save_input(permitted).receipt_adjustments
    end

    adjustments_attributes = permitted["receipt_adjustments_attributes"]
    return [] if adjustments_attributes.blank?

    adjustments_attributes.values.reject do |adjustment_attributes|
      ActiveModel::Type::Boolean.new.cast(adjustment_attributes["_destroy"])
    end
  end

  def amount_receipt_payments(permitted, context)
    if context == :edit_save && @receipt&.persisted?
      return receipt_edit_save_input(permitted).receipt_payments
    end

    payments_attributes = permitted["receipt_payments_attributes"]
    return [] if payments_attributes.blank?

    payments_attributes.values.reject do |payment_attributes|
      ActiveModel::Type::Boolean.new.cast(payment_attributes["_destroy"])
    end
  end

  def amount_receipt(permitted, context, clear_amounts: false)
    amounts = if clear_amounts
      permitted.except("subtotal_amount", "tax_amount", "total_amount", "tax_rate")
    elsif context == :edit_save && @receipt&.persisted?
      existing_amounts = {
        "subtotal_amount" => @receipt.subtotal_amount,
        "tax_amount" => @receipt.tax_amount,
        "total_amount" => @receipt.total_amount,
        "tax_rate" => @receipt.tax_rate
      }

      existing_amounts.merge(permitted) do |_key, existing_value, permitted_value|
        permitted_value.presence || existing_value
      end
    else
      permitted
    end

    result = %w[subtotal_amount tax_amount total_amount tax_rate].each_with_object(amounts.dup) do |field, normalized|
      normalized["amount_#{field}_submitted"] = permitted.key?(field)
    end

    if context == :edit_save && @receipt&.persisted?
      result.merge!(@receipt.amount_source_semantics_for_edit)
      result["calculation_settings"] = permitted.fetch("calculation_settings", @receipt.calculation_settings)
    end
    result
  end

  def clear_amounts_for_deleted_receipt_items?(permitted, context)
    return false unless context == :edit_save
    return false unless @receipt&.persisted?

    items_attributes = permitted["receipt_items_attributes"]
    return false if items_attributes.blank?
    return false if amount_receipt_items(permitted, context).present?

    items_attributes.values.any? do |item_attributes|
      item_attributes["id"].present? && ActiveModel::Type::Boolean.new.cast(item_attributes["_destroy"])
    end
  end

  def amount_receipt_tax_details(context)
    return [] unless context == :edit_save
    return [] unless @receipt&.persisted?

    @receipt.receipt_tax_details.map do |tax_detail|
      {
        rate: tax_detail.rate,
        net_amount: tax_detail.net_amount,
        amount: tax_detail.amount,
        description: tax_detail.description
      }
    end
  end

  def amount_receipt_tax_details_for_limit(permitted, context)
    tax_details_attributes = permitted["receipt_tax_details_attributes"]
    if tax_details_attributes.present?
      values = tax_details_attributes.respond_to?(:values) ? tax_details_attributes.values : Array(tax_details_attributes)
      return values.reject do |tax_detail_attributes|
        ActiveModel::Type::Boolean.new.cast(tax_detail_attributes["_destroy"])
      end
    end

    amount_receipt_tax_details(context)
  end

  def receipt_edit_save_input(permitted)
    if @receipt_edit_save_input_params_id != permitted.object_id
      @receipt_edit_save_input = Receipts::Editing.build_input(receipt: @receipt, permitted: permitted.deep_dup)
      @receipt_edit_save_input_params_id = permitted.object_id
    end

    @receipt_edit_save_input
  end

  def receipt_edit_save_change_set(permitted, context)
    return unless context == :edit_save
    return unless @receipt&.persisted?

    if @receipt_edit_save_change_set_params_id != permitted.object_id
      @receipt_edit_save_change_set = Receipts::Editing.change_set(receipt: @receipt, permitted: permitted)
      @receipt_edit_save_change_set_params_id = permitted.object_id
    end

    @receipt_edit_save_change_set
  end

  def receipt_edit_save_consistency_guard(permitted, amount_result)
    input = receipt_edit_save_input(permitted)

    Receipts::Editing.check_consistency(
      receipt_items: input.receipt_items,
      receipt_adjustments: input.receipt_adjustments,
      receipt_payments: input.receipt_payments,
      amount_result: amount_result,
      calculation_settings: permitted.fetch("calculation_settings", @receipt.calculation_settings)
    )
  end

  def reset_receipt_edit_save_input!
    @receipt_edit_save_input = nil
    @receipt_edit_save_input_params_id = nil
    @receipt_edit_save_change_set = nil
    @receipt_edit_save_change_set_params_id = nil
  end

  def clear_review_flags_for_edited_items!(permitted)
    items_attributes = permitted["receipt_items_attributes"]
    return if items_attributes.blank?

    existing_items = @receipt.receipt_items.index_by { |item| item.id.to_s }

    items_attributes.each_value do |item_attributes|
      next if ActiveModel::Type::Boolean.new.cast(item_attributes["_destroy"])

      item = existing_items[item_attributes["id"].to_s]
      next if item.blank?

      state = Receipts::Editing.item_review_state(
        item: item,
        submitted_attributes: item_attributes,
        inherited_review_reasons: @receipt.review_reasons
      )
      item_attributes["needs_review"] = state.needs_review
      item_attributes["review_reasons"] = state.review_reasons
    end
  end

  def normalize_search_query(value)
    value.to_s.strip.first(MAX_SEARCH_QUERY_LENGTH)
  end

  def render_invalid_search_query
    message = t("search.realtime.invalid_query_message")

    if realtime_search_request? || request.format.json?
      render json: { error: "invalid_search_query", message: message }, status: :unprocessable_content
      return
    end

    prepare_receipt_index_query(current_user.receipts.active_for_user.none)
    receipts_scope = @receipt_index_query.scope
    @pagy, @receipts = pagy(:offset, receipts_scope, limit: @per_page)
    assign_receipts_index_summary(receipts_scope)
    assign_receipt_index_count_summary
    flash.now[:alert] = message
    render :index, status: :unprocessable_content, formats: :html
  end

  def realtime_search_request?
    request.headers["X-Recify-Search"] == "realtime"
  end

  def assign_receipts_index_summary(receipts_scope)
    summary = Receipts::SummaryQuery.call(user: current_user, scope: receipts_scope)

    @receipts_count = summary.receipts_count
    @current_month_total = summary.current_month_total
    @overall_total = summary.overall_total
    @processing_count = summary.processing_count
    @review_needed_count = summary.review_needed_count
    @failed_count = summary.failed_count
    @monthly_change_label = summary.monthly_change_label
    @monthly_change_icon = summary.monthly_change_icon
    @monthly_change_icon_class = summary.monthly_change_icon_class
  end

  def suspicious_search_query?(query)
    query.present? && query.match?(SUSPICIOUS_SEARCH_PATTERN)
  end

  def log_suspicious_search_query(query)
    Rails.logger.warn(
      "[Receipts::SearchForm] suspicious_query user_id=#{current_user.id} query_length=#{query.length}"
    )
  end
end

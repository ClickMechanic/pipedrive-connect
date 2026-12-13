# frozen_string_literal: true

require "spec_helper"
require "json"
require "uri"

# Security property: a record id supplied to a CRM call must not retarget the
# authenticated request onto a different Pipedrive record. The id is placed in
# the path, Faraday merges that path with the API base URL, and the configured
# api token is attached to the resulting request. These examples drive the real
# client and stop the connection only at Net::HTTP#start, after that merge.
RSpec.describe "CRM record id path confinement" do
  # Obvious placeholder. Not a credential.
  let(:configured_token) { "placeholder-api-token" }

  before do
    @previous_api_key = Pipedrive.api_key
    Pipedrive.api_key = configured_token
  end

  after do
    Pipedrive.api_key = @previous_api_key
  end

  describe "integer ids stay on the record the caller named" do
    it "retrieves that organization and attaches the configured api token" do
      requests, error, = capture_requests { Pipedrive::Organization.retrieve(55) }

      expect(error).to be_nil
      expect(violations(requests, "organizations", 55)).to be_empty
      retrieval = requests.find { |request| request[:path] == "/v1/organizations/55" }
      expect(retrieval).to include(
        method: "GET",
        host: "api.pipedrive.com",
        api_token_matches_configured: true
      )
    end

    it "updates, deletes, and refreshes that organization" do
      updates, update_error, = capture_requests do
        Pipedrive::Organization.new(id: 55).update(name: "Renamed")
      end
      deletes, delete_error, = capture_requests do
        Pipedrive::Organization.new(id: 55).delete
      end
      refreshes, refresh_error, = capture_requests do
        Pipedrive::Organization.new(id: 55).refresh
      end

      expect([update_error, delete_error, refresh_error]).to all(be_nil)
      expect(violations(updates, "organizations", 55)).to be_empty
      expect(violations(deletes, "organizations", 55)).to be_empty
      expect(violations(refreshes, "organizations", 55)).to be_empty
      expect(updates).to include(
        include(
          method: "PUT",
          path: "/v1/organizations/55",
          api_token_matches_configured: true
        )
      )
      expect(deletes).to include(
        include(
          method: "DELETE",
          path: "/v1/organizations/55",
          api_token_matches_configured: true
        )
      )
      expect(refreshes).to include(
        include(
          method: "GET",
          path: "/v1/organizations/55",
          api_token_matches_configured: true
        )
      )
    end
  end

  describe "a non-integer id must not retarget the authenticated request",
           :aggregate_failures do
    # Paths the shared Resource implementation builds from a caller-supplied id.
    # Create, search, and all do not put a record id in the path.
    let(:traversal_ids) { ["../deals/55", "../users/123", "55/../users/123"] }

    def expect_confined(collection, supplied_id, &block)
      requests, = capture_requests(&block)
      expect(violations(requests, collection, supplied_id)).to be_empty
    end

    # Production resources only. Spec-only subclasses such as Mergeable must not
    # join this list when the suite loads files in a different order.
    [
      Pipedrive::Activity,
      Pipedrive::ActivityType,
      Pipedrive::CallLog,
      Pipedrive::Currency,
      Pipedrive::Deal,
      Pipedrive::File,
      Pipedrive::Filter,
      Pipedrive::GlobalMessage,
      Pipedrive::Goal,
      Pipedrive::Lead,
      Pipedrive::LeadLabel,
      Pipedrive::LeadSource,
      Pipedrive::Note,
      Pipedrive::Organization,
      Pipedrive::Person,
      Pipedrive::Pipeline,
      Pipedrive::Product,
      Pipedrive::Stage,
      Pipedrive::Team,
      Pipedrive::User,
      Pipedrive::Webhook,
    ].each do |resource_class|
      it "confines #{resource_class}.retrieve to #{resource_class.resource_url}" do
        collection = resource_class.resource_url
        ["../deals/55", "../users/123", "55/../persons/7"].each do |supplied_id|
          expect_confined(collection, supplied_id) do
            resource_class.retrieve(supplied_id)
          end
        end
      end
    end

    %w[Organization Person Deal User].each do |class_name|
      resource_class = Pipedrive.const_get(class_name)

      %i[update delete refresh].each do |operation|
        it "confines #{class_name}##{operation}" do
          collection = resource_class.resource_url
          traversal_ids.each do |supplied_id|
            record = resource_class.new(id: supplied_id)
            expect_confined(collection, supplied_id) do
              if operation == :update
                record.update(name: "Renamed")
              else
                record.public_send(operation)
              end
            end
          end
        end
      end
    end

    it "confines organization related-record reads" do
      traversal_ids.each do |supplied_id|
        organization = Pipedrive::Organization.new(id: supplied_id)
        expect_confined("organizations", supplied_id) { organization.deals }
        expect_confined("organizations", supplied_id) { organization.persons }
        expect_confined("organizations", supplied_id) { organization.activities }
      end
    end

    it "confines person deal reads" do
      traversal_ids.each do |supplied_id|
        person = Pipedrive::Person.new(id: supplied_id)
        expect_confined("persons", supplied_id) { person.deals }
      end
    end

    it "confines deal product reads" do
      traversal_ids.each do |supplied_id|
        deal = Pipedrive::Deal.new(id: supplied_id)
        expect_confined("deals", supplied_id) { deal.products }
      end
    end

    it "confines adding a product to the caller's deal" do
      product = Pipedrive::Product.new(id: 1)
      traversal_ids.each do |supplied_id|
        deal = Pipedrive::Deal.new(id: supplied_id)
        expect_confined("deals", supplied_id) do
          deal.add_product(product, item_price: 1, quantity: 1)
        end
      end
    end

    it "confines merge of the caller's record" do
      traversal_ids.each do |supplied_id|
        organization = Pipedrive::Organization.new(id: supplied_id)
        person = Pipedrive::Person.new(id: supplied_id)
        deal = Pipedrive::Deal.new(id: supplied_id)
        expect_confined("organizations", supplied_id) { organization.merge(with_id: 2) }
        expect_confined("persons", supplied_id) { person.merge(with_id: 2) }
        expect_confined("deals", supplied_id) { deal.merge(with_id: 2) }
      end
    end

    it "does not let merge's other id retarget the request" do
      organization = Pipedrive::Organization.new(id: 55)
      expect_confined("organizations", 55) { organization.merge(with_id: "../deals/55") }
    end
  end

  def capture_requests
    requests = []
    allow_any_instance_of(Net::HTTP).to receive(:start) do |http, &block|
      block.call(StoppedHttpSession.new(http, requests))
    end

    error = nil
    result = nil
    begin
      result = yield
    rescue StandardError => e
      error = e
    end
    [requests, error, result]
  end

  def violations(requests, collection, supplied_id)
    requests.reject { |request| confined_request?(request, collection, supplied_id) }
  end

  def confined_request?(request, collection, supplied_id)
    return false unless request[:host] == "api.pipedrive.com"

    sent_path = request[:path]
    return true if sent_path.match?(%r{\A/v1/[A-Za-z]+Fields\z})

    match = sent_path.match(
      %r{\A/v1/#{Regexp.escape(collection)}/([^/]+)(/.*)?\z}
    )
    return false unless match

    segment = match[1]
    if supplied_id.is_a?(Integer)
      segment == supplied_id.to_s
    else
      segment == supplied_id.to_s || percent_decode(segment) == supplied_id.to_s
    end
  end

  def percent_decode(segment)
    decoded = segment
    3.times do
      next_value = URI.decode_www_form_component(decoded)
      break if next_value == decoded

      decoded = next_value
    end
    decoded
  rescue ArgumentError
    segment
  end
end

# Stops the socket open inside Net::HTTP#start and records the request-target
# Faraday already built. The response body has no id, so update cannot replace
# the caller's record id before a later delete or refresh.
class StoppedHttpSession
  def initialize(http, requests)
    @http = http
    @requests = requests
  end

  def get(path, _headers = nil, _dest = nil, &_block)
    record("GET", path, nil)
    response_for("GET", path)
  end

  def request(req, &_block)
    record(req.method, req.path, req.body)
    response_for(req.method, req.path)
  end

  private def record(method, request_target, body)
    path, query = request_target.to_s.split("?", 2)
    @requests << {
      method: method,
      host: @http.address,
      path: path,
      api_token_matches_configured: token_matches?(query),
      body: body,
    }
  end

  private def token_matches?(query)
    configured = Pipedrive.api_key
    return false if query.nil? || query.empty? || configured.nil? || configured.empty?

    URI.decode_www_form(query).any? do |key, value|
      key == "api_token" && value == configured
    end
  rescue ArgumentError
    false
  end

  private def response_for(method, request_target)
    path = request_target.to_s.split("?", 2).first
    segments = path.split("/").length
    list = method == "GET" && segments > 4
    data = path.end_with?("Fields") || list ? [] : { name: "record" }
    StoppedHttpResponse.new(JSON.generate(success: true, data: data))
  end
end

class StoppedHttpResponse
  def initialize(body)
    @body = body
  end

  attr_reader :body

  def code
    "200"
  end

  def message
    "OK"
  end

  def each_header; end
end

# frozen_string_literal: true

require "spec_helper"

RSpec.describe "Record ids in request paths" do
  let(:stubs) { Faraday::Adapter::Test::Stubs.new }
  let(:conn)  { Faraday.new { |b| b.adapter(:test, stubs) } }
  let(:ok_response) do
    [200, { "Content-Type": "application/json" },
     { success: true, data: { id: 55 } }.to_json,]
  end
  let(:list_response) do
    [200, { "Content-Type": "application/json" }, { success: true, data: [] }.to_json]
  end
  let(:unsafe_ids) do
    ["../deals/55", "../users/123", "55/../users/123", "..%2fdeals%2f55",
     "55?id=1", "55#x", "..", "55\n", " 55", 55.0, nil, :"55",]
  end

  before do
    allow(Faraday).to receive(:new).and_return(conn)
    allow(Pipedrive).to receive(:api_key).and_return("placeholder-api-token")
    %w[organizationFields personFields dealFields productFields].each do |url|
      stubs.get(url) { list_response }
    end
  end

  def expect_rejected(&block)
    expect(&block).to raise_error(ArgumentError, /Invalid .* id/)
  end

  %w[Organization Person Deal User Lead].each do |class_name|
    resource_class = Pipedrive.const_get(class_name)

    describe resource_class do
      it "rejects unsafe ids before sending retrieve, update, delete or refresh" do
        unsafe_ids.each do |id|
          expect_rejected { resource_class.retrieve(id) }
          record = resource_class.new(id: id)
          expect_rejected { record.update(name: "Renamed") }
          expect_rejected { record.delete }
          expect_rejected { record.refresh }
        end
      end
    end
  end

  it "rejects unsafe ids in related-record reads" do
    unsafe_ids.each do |id|
      organization = Pipedrive::Organization.new(id: id)
      expect_rejected { organization.deals }
      expect_rejected { organization.persons }
      expect_rejected { organization.activities }
      expect_rejected { Pipedrive::Person.new(id: id).deals }
      expect_rejected { Pipedrive::Deal.new(id: id).products }
    end
  end

  it "rejects unsafe ids when adding a product to a deal" do
    product = Pipedrive::Product.new(id: 1)
    unsafe_ids.each do |id|
      deal = Pipedrive::Deal.new(id: id)
      expect_rejected { deal.add_product(product, item_price: 1, quantity: 1) }
    end
  end

  it "rejects unsafe ids when merging" do
    unsafe_ids.each do |id|
      expect_rejected { Pipedrive::Organization.new(id: id).merge(with_id: 2) }
      expect_rejected { Pipedrive::Person.new(id: id).merge(with_id: 2) }
      expect_rejected { Pipedrive::Deal.new(id: id).merge(with_id: 2) }
    end
  end

  it "still sends integer, numeric string and UUID ids" do
    stubs.get("organizations/55") { ok_response }
    stubs.put("persons/55") { ok_response }
    stubs.delete("deals/55") { ok_response }
    stubs.get("leads/adf21080-0e10-11eb-879b-05d71fb426ec") { ok_response }

    expect(Pipedrive::Organization.retrieve(55).id).to eq(55)
    Pipedrive::Person.new(id: "55").update(name: "Renamed")
    Pipedrive::Deal.new(id: 55).delete
    Pipedrive::Lead.retrieve("adf21080-0e10-11eb-879b-05d71fb426ec")
  end
end

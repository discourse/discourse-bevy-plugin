# frozen_string_literal: true

describe BevyPlugin::WebhooksController do
  let(:bevy_event_payload) do
    JSON.parse(File.read(File.join(__dir__, "../../fixtures/json/bevy_event_payload.json")))
  end

  before do
    SiteSetting.bevy_plugin_enabled = true
    SiteSetting.discourse_events_enabled = true
    SiteSetting.discourse_post_event_enabled = true
    Jobs.run_immediately!
  end

  def send_webhook(payload, secret: "test")
    post "/bevy/webhooks.json",
         params: payload.to_json,
         headers: {
           "X-BEVY-SECRET": secret,
           CONTENT_TYPE: "application/json",
         }
  end

  def make_canceled_payload(base_payload, event_id: nil, title: nil)
    canceled = base_payload.deep_dup
    canceled.first["data"].first["status"] = "Canceled"
    canceled.first["data"].first["id"] = event_id if event_id
    canceled.first["data"].first["title"] = title if title
    canceled.first["data"].first["updated_ts"] = (Time.now + 1.hour).to_s
    canceled
  end

  describe "#receive" do
    describe "invalid authorization token" do
      before { SiteSetting.bevy_webhook_api_key = "test" }

      it "returns 401 unauthorized when signature doesn't match" do
        send_webhook(bevy_event_payload, secret: "wrong-token")

        expect(response.status).to eq(401)
        expect(response.parsed_body["error"]).to eq("Unauthorized")
      end

      it "returns 401 unauthorized when signature is missing" do
        send_webhook(bevy_event_payload, secret: nil)

        expect(response.status).to eq(401)
        expect(response.parsed_body["error"]).to eq("Unauthorized")
      end
    end

    describe "valid authorization token" do
      before { SiteSetting.bevy_webhook_api_key = "test" }

      context "when webhook type is event" do
        it "creates a bevy_event and topic with an event" do
          send_webhook(bevy_event_payload)

          expect(response.status).to eq(200)

          bevy_event_topic = Topic.last
          payload_data = bevy_event_payload.first["data"].first
          bevy_event = BevyEvent.last

          expect(bevy_event.bevy_event_id).to eq(payload_data["id"])
          expect(bevy_event.post_id).to eq(Post.last.id)
          expect(bevy_event.bevy_updated_ts).to be_present

          expect(bevy_event_topic.title).to eq(payload_data["title"])
          expect(bevy_event_topic.first_post.raw).to include("Bevy")

          expect(
            DiscourseEvents::Events::EventDate.last.starts_at.strftime("%Y-%m-%d %H:%M"),
          ).to eq(Time.parse(payload_data["start_date"]).utc.strftime("%Y-%m-%d %H:%M"))
          expect(DiscourseEvents::Events::EventDate.last.ends_at.strftime("%Y-%m-%d %H:%M")).to eq(
            Time.parse(payload_data["end_date"]).utc.strftime("%Y-%m-%d %H:%M"),
          )
        end

        it "can use extra fields to create a bevy_event and topic with an event" do
          bevy_event_payload.first["data"].first["description"] = "Updated Event Title"

          send_webhook(bevy_event_payload)

          expect(response.status).to eq(200)

          bevy_event_topic = Topic.last
          payload_data = bevy_event_payload.first["data"].first
          bevy_event = BevyEvent.last

          expect(bevy_event.bevy_event_id).to eq(payload_data["id"])
          expect(bevy_event.post_id).to eq(Post.last.id)
          expect(bevy_event.bevy_updated_ts).to be_present

          expect(bevy_event_topic.title).to eq(payload_data["title"])
          expect(bevy_event_topic.first_post.raw).to include(
            bevy_event_payload.first["data"].first["description"],
          )

          expect(
            DiscourseEvents::Events::EventDate.last.starts_at.strftime("%Y-%m-%d %H:%M"),
          ).to eq(Time.parse(payload_data["start_date"]).utc.strftime("%Y-%m-%d %H:%M"))
          expect(DiscourseEvents::Events::EventDate.last.ends_at.strftime("%Y-%m-%d %H:%M")).to eq(
            Time.parse(payload_data["end_date"]).utc.strftime("%Y-%m-%d %H:%M"),
          )
        end

        it "updates an existing event when webhook is received again" do
          send_webhook(bevy_event_payload)

          expect(response.status).to eq(200)

          topic = Topic.last
          bevy_event = BevyEvent.last

          updated_payload = bevy_event_payload.deep_dup
          updated_payload.first["data"].first["title"] = "Updated Event Title"
          updated_payload.first["data"].first["description_short"] = "Updated description"
          updated_payload.first["data"].first["updated_ts"] = "#{Time.now}"

          expect {
            send_webhook(updated_payload)

            expect(response.status).to eq(200)
          }.to not_change { Topic.count }.and(not_change { BevyEvent.count })

          topic.reload
          expect(topic.title).to eq("Updated Event Title")
          expect(topic.first_post.raw).to include("Updated description")

          # BevyEvent should still point to the same topic
          expect(bevy_event.reload.post.topic.id).to eq(topic.id)
        end

        it "updates bevy_updated_ts when event is created" do
          timestamp = "2026-04-06T12:00:00.000000-09:00"
          payload = bevy_event_payload.deep_dup
          payload.first["data"].first["updated_ts"] = timestamp

          send_webhook(payload)
          expect(response.status).to eq(200)

          bevy_event = BevyEvent.last
          expect(bevy_event.bevy_updated_ts).to eq(Time.parse(timestamp))
        end

        it "updates bevy_updated_ts when existing event is processed" do
          initial_timestamp = bevy_event_payload.first["data"].first["updated_ts"]

          send_webhook(bevy_event_payload)
          expect(response.status).to eq(200)

          bevy_event = BevyEvent.last
          expect(bevy_event.bevy_updated_ts).to eq(Time.parse(initial_timestamp))

          # Send updated event with newer timestamp
          newer_timestamp = Time.now.to_s
          updated_payload = bevy_event_payload
          updated_payload.first["data"].first["title"] = "Updated Title"
          updated_payload.first["data"].first["updated_ts"] = newer_timestamp

          send_webhook(updated_payload)
          expect(response.status).to eq(200)

          bevy_event.reload
          expect(bevy_event.bevy_updated_ts).to eq(Time.parse(newer_timestamp))
        end

        it "applies tags from JMESPath rules to created topics" do
          SiteSetting.bevy_events_tag_rules =
            "has-venue,venue_name|virtual,event_type_title == 'Virtual Event type'"

          send_webhook(bevy_event_payload)

          expect(response.status).to eq(200)

          topic = Topic.last
          tag_names = topic.tags.pluck(:name)

          # venue_name is present in fixture, so "has-venue" should be added
          expect(tag_names).to include("has-venue")

          expect(tag_names).to include("virtual")
        end

        it "updates tags when event is updated" do
          SiteSetting.bevy_events_tag_rules = "has-venue,venue_name"

          send_webhook(bevy_event_payload)

          topic = Topic.last
          expect(topic.tags.pluck(:name)).to include("has-venue")

          updated_payload = bevy_event_payload.deep_dup
          updated_payload.first["data"].first["venue_name"] = nil
          updated_payload.first["data"].first["updated_ts"] = "#{Time.now}"

          send_webhook(updated_payload)

          topic.reload
          expect(topic.tags.pluck(:name)).not_to include("has-venue")
        end

        it "allows retry when BevyEvent exists but topic creation failed" do
          payload_data = bevy_event_payload.first["data"].first
          timestamp = Time.parse(payload_data["updated_ts"])

          bevy_event =
            BevyEvent.create!(bevy_event_id: payload_data["id"], bevy_updated_ts: timestamp)

          expect(bevy_event.post_id).to be_nil
          expect(BevyEvent.count).to eq(1)
          expect(Topic.count).to eq(0)

          send_webhook(bevy_event_payload)

          expect(response.status).to eq(200)
          expect(BevyEvent.count).to eq(1)
          expect(Topic.count).to eq(1)

          bevy_event.reload
          expect(bevy_event.post_id).to be_present
          expect(bevy_event.post.topic.title).to eq(payload_data["title"])
        end

        it "filters out expired events but processes valid ones in the same payload" do
          send_webhook(bevy_event_payload)
          expect(response.status).to eq(200)
          expect(BevyEvent.count).to eq(1)
          expect(Topic.count).to eq(1)

          expired_event = JSON.parse(bevy_event_payload.first["data"].first.to_json)

          new_event = JSON.parse(bevy_event_payload.first["data"].first.to_json)
          new_event["id"] = 1234
          new_event["title"] = "New Event Title"
          new_event["updated_ts"] = (Time.now + 1.hour).to_s

          mixed_payload = [{ "type" => "event", "data" => [expired_event, new_event] }]

          expect { send_webhook(mixed_payload) }.to change { Topic.count }.by(1).and(
            change { BevyEvent.count }.by(1),
          )

          expect(response.status).to eq(200)
          response_data = response.parsed_body
          expect(response_data["success"]).to be true
          expect(response_data["processed"]).to eq(1)

          new_bevy_event = BevyEvent.find_by(bevy_event_id: new_event["id"])
          expect(new_bevy_event).to be_present
          expect(new_bevy_event.post.topic.title).to eq("New Event Title")
        end

        it "processes webhook with newer timestamp even when post exists" do
          send_webhook(bevy_event_payload)

          expect(response.status).to eq(200)
          original_topic = Topic.last

          updated_payload = bevy_event_payload.deep_dup
          updated_payload.first["data"].first["title"] = "Updated Title"
          updated_payload.first["data"].first["updated_ts"] = (Time.now + 1.hour).to_s

          send_webhook(updated_payload)

          expect(response.status).to eq(200)
          expect(Topic.count).to eq(1)
          original_topic.reload
          expect(original_topic.title).to eq("Updated Title")
        end

        it "returns success with 0 processed when all events in payload are expired" do
          first_payload = JSON.parse(bevy_event_payload.to_json)
          send_webhook(first_payload)
          expect(response.status).to eq(200)

          second_payload = JSON.parse(bevy_event_payload.to_json)
          second_payload.first["data"].first["id"] = 456
          second_payload.first["data"].first["title"] = "Second Event"
          send_webhook(second_payload)
          expect(response.status).to eq(200)

          expect(BevyEvent.count).to eq(2)
          expect(Topic.count).to eq(2)

          event_1 = first_payload.first["data"].first
          event_2 = second_payload.first["data"].first
          all_expired_payload = [{ "type" => "event", "data" => [event_1, event_2] }]

          expect { send_webhook(all_expired_payload) }.to not_change { Topic.count }.and(
            not_change { BevyEvent.count },
          )

          expect(response.status).to eq(200)
          response_data = response.parsed_body
          expect(response_data["success"]).to be true
          expect(response_data["processed"]).to eq(0)
        end

        context "when event is hidden or is test" do
          it "does not create a topic or bevy event for a hidden event" do
            hidden_payload = bevy_event_payload.deep_dup
            hidden_payload.first["data"].first["is_hidden"] = true
            expect { send_webhook(hidden_payload) }.to not_change { Topic.count }.and(
              not_change { BevyEvent.count },
            )

            expect(response.status).to eq(200)
          end

          it "does not create a topic or bevy event for a test event" do
            hidden_payload = bevy_event_payload.deep_dup
            hidden_payload.first["data"].first["is_test"] = true
            expect { send_webhook(hidden_payload) }.to not_change { Topic.count }.and(
              not_change { BevyEvent.count },
            )

            expect(response.status).to eq(200)
          end

          it "removes topic and BevyEvent when event becomes hidden" do
            send_webhook(bevy_event_payload)
            expect(response.status).to eq(200)

            bevy_event = BevyEvent.last
            expect(bevy_event.post_id).to be_present
            topic_id = bevy_event.post.topic.id

            hidden_payload = bevy_event_payload.deep_dup
            hidden_payload.first["data"].first["is_hidden"] = true
            hidden_payload.first["data"].first["updated_ts"] = (Time.now + 1.hour).to_s

            expect { send_webhook(hidden_payload) }.to change { BevyEvent.count }.by(-1).and(
              change { Topic.count }.by(-1),
            )

            expect(response.status).to eq(200)
            expect(BevyEvent.find_by(id: bevy_event.id)).to be_nil
            expect(Topic.find_by(id: topic_id)).to be_nil
          end

          it "handles is_hidden=false as a normal published event" do
            visible_payload = bevy_event_payload.deep_dup
            visible_payload.first["data"].first["is_hidden"] = false

            expect { send_webhook(visible_payload) }.to change { Topic.count }.by(1).and(
              change { BevyEvent.count }.by(1),
            )

            expect(response.status).to eq(200)
          end
        end

        context "when event status is Canceled" do
          it "updates existing event when status is changed to Canceled" do
            send_webhook(bevy_event_payload)
            expect(response.status).to eq(200)
            topic = Topic.last
            original_raw = topic.first_post.raw

            expect(original_raw).to include("discourse-post-event")
            expect(original_raw).to include("View and RSVP")

            expect(original_raw).to include("My Event description")
            expect(original_raw).to include("Boca Juniors")

            bevy_event = BevyEvent.last

            canceled_payload =
              make_canceled_payload(bevy_event_payload, title: "CANCELED: My Event Title")

            expect { send_webhook(canceled_payload) }.to not_change { Topic.count }.and(
              not_change { BevyEvent.count },
            )

            expect(response.status).to eq(200)
            response_data = response.parsed_body

            expect(response_data["success"]).to be true
            expect(response_data["topics"]).to be_present
            expect(response_data["topics"].first["status"]).to eq("Canceled")
            expect(response_data["topics"].first["bevy_event_id"]).to eq(
              bevy_event_payload.first["data"].first["id"],
            )

            topic.reload
            expect(topic.title).to eq("CANCELED: My Event Title")

            expect(topic.first_post.raw).to include("My Event description")
            expect(topic.first_post.raw).to include("Boca Juniors")
            expect(topic.first_post.raw).not_to include("discourse-post-event")
            expect(topic.first_post.raw).not_to include("View and RSVP")

            expect(topic.first_post.revisions.last.modifications["edit_reason"].last).to eq(
              "Canceled from Bevy webhook",
            )

            expect(bevy_event.reload.post.topic.id).to eq(topic.id)
          end

          it "removes the Bevy URL from canceled events" do
            send_webhook(bevy_event_payload)
            expect(response.status).to eq(200)
            topic = Topic.last
            payload_url = bevy_event_payload.first["data"].first["url"]

            expect(topic.first_post.raw).to include(payload_url)

            canceled_payload = make_canceled_payload(bevy_event_payload)

            send_webhook(canceled_payload)

            expect(response.status).to eq(200)

            topic.reload
            expect(topic.first_post.raw).not_to include(payload_url)
          end

          it "does not create a new topic for a canceled event that doesn't exist" do
            canceled_payload = make_canceled_payload(bevy_event_payload, event_id: 999_999)

            initial_topic_count = Topic.count

            send_webhook(canceled_payload)

            expect(response.status).to eq(200)
            response_data = response.parsed_body

            expect(response_data["success"]).to be true
            expect(response_data["topics"]).to be_empty

            expect(Topic.count).to eq(initial_topic_count)
            expect(BevyEvent.find_by(bevy_event_id: 999_999)).to be_nil
          end
        end
      end

      context "when webhook type is attendee" do
        fab!(:post_event, :post)
        fab!(:event) { Fabricate(:event, post: post_event) }

        let!(:bevy_attendee_payload) do
          JSON.parse(
            File.read(File.join(__dir__, "../../fixtures/json/bevy_attendee_payload.json")),
          )
        end

        # Has to use let! otherwise it complains about bevy_attendee_payload being used here
        let!(:bevy_event) do
          Fabricate(
            :bevy_event,
            bevy_event_id: bevy_attendee_payload.first["data"].first["event_id"],
            post: post_event,
          )
        end
        let!(:user) { Fabricate(:user, email: bevy_attendee_payload.first["data"].first["email"]) }
        let!(:user2) do
          Fabricate(:user, email: bevy_attendee_payload.first["data"].second["email"])
        end

        it "syncs checked-in and registered attendees as going" do
          bevy_attendee_payload.first["data"].first["status"] = "checked-in"

          send_webhook(bevy_attendee_payload)

          expect(response.status).to eq(200)
          expect(response.parsed_body["topics"]).to contain_exactly(
            { "bevy_event_id" => bevy_event.bevy_event_id, "attendees_synced" => 2 },
          )
          expect(event.invitees.pluck(:user_id, :status)).to contain_exactly(
            [user.id, DiscourseEvents::Events::Invitee.statuses[:going]],
            [user2.id, DiscourseEvents::Events::Invitee.statuses[:going]],
          )
        end

        it "creates an invitees and is able to update them" do
          send_webhook(bevy_attendee_payload)

          expect(DiscourseEvents::Events::Invitee.count).to eq(2)

          invitee1 = DiscourseEvents::Events::Invitee.find_by(user: user)
          invitee2 = DiscourseEvents::Events::Invitee.find_by(user: user2)

          expect(invitee1).to be_present
          expect(invitee2).to be_present

          expect(invitee1.status).to eq(DiscourseEvents::Events::Invitee.statuses[:going])
          expect(invitee2.status).to eq(DiscourseEvents::Events::Invitee.statuses[:going])

          bevy_attendee_payload.first["data"].first["status"] = "deleted"

          send_webhook(bevy_attendee_payload)

          invitee1.reload
          invitee2.reload

          expect(invitee1.status).to eq(DiscourseEvents::Events::Invitee.statuses[:not_going])
          expect(invitee2.status).to eq(DiscourseEvents::Events::Invitee.statuses[:going])
        end
      end
    end
  end
end

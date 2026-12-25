# A streaming action inside connected_to: it parks (sleep) while the loop
# serves other requests, which must not see its shard, nor it theirs.
class LiveController < ApplicationController
  include ActionController::Live

  def shard
    ActiveRecord::Base.connected_to(shard: :shard_one) do
      response.stream.write("before:#{ActiveRecord::Base.current_shard}:#{Event.count}\n")
      sleep 0.6
      response.stream.write("after:#{ActiveRecord::Base.current_shard}:#{Event.count}\n")
    end
  ensure
    response.stream.close
  end
end

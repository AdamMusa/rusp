# A response body that fails while the event loop writes it: its head is
# already out and the request's rescue is behind it, so the exception
# escapes the connection's handling (EventLoop: the error budget).
class SvFailingStream < Rusp::BodyStream
  def pump(out)
    raise ArgumentError, "a body that fails while it is written"
  end
end

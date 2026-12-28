class GreetJob < Rusp::Job
  def perform(args)
    Rusp.logger.info("greeting #{args["name"]}")
  end
end

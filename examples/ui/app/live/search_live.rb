class SearchLive < Facet::Live
  def mount(params)
    @q = params[:q].to_s
    run_search
  end

  def search(params)
    @q = params[:q].to_s
    run_search
    push_patch(to: "/live?q=" + Facet::Params.escape(@q))
  end

  private

  def run_search
    @results = @q.empty? ? [] : Product.where("name LIKE ?", "%" + @q + "%").order(:name).limit(10).to_a
  end
end

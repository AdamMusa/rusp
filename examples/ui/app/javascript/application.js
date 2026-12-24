import "@hotwired/turbo"
import { greet } from "controllers/hello"
document.documentElement.dataset.greeting = greet("importmap")

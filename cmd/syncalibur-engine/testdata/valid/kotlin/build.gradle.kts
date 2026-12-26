plugins { kotlin("jvm") version "2.0.0" }
tasks.register("hi") { doLast { println("don't (") } }

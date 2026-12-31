# Make or update test users at a subscription tier, inside the web container.
# tools/test-users.sh runs it; don't run it by hand:
#
#   docker compose exec -T -e TIERS_YAML -e TIER -e COUNT -e TEST_TIER_PASSWORD web \
#     bundle exec rails runner "$(cat tools/test-users.rb)"
#
# TIERS_YAML is test-users/tiers.yml. TIER is a tier name or "all", COUNT how
# many users per tier. Safe to run again: an existing user gets its password
# reset to TEST_TIER_PASSWORD and its enrolments brought in line with the tier.
# Prints one line per user, ROW=<json>, and never the password.
require "yaml"
require "json"

tiers = YAML.safe_load(ENV.fetch("TIERS_YAML")).fetch("tiers")
want = ENV.fetch("TIER")
count = Integer(ENV.fetch("COUNT", "1"))
password = ENV.fetch("TEST_TIER_PASSWORD")
abort "TEST_TIER_PASSWORD is too short" if password.length < 8
abort "COUNT must be 1 to 50" unless (1..50).cover?(count)
names = want == "all" ? tiers.keys : [want]
names.each { |n| abort "No tier #{n}. Tiers: #{tiers.keys.join(', ')}" unless tiers.key?(n) }

# On this Canvas image Account.default.id comes back as a global id
# (10000000000001) while the row is id 1, so a pseudonym saved with
# account: account fails its foreign key. Use the local id, as
# tools/canvas-token.rb does. One root account, so no scoping by account.
account = Account.default
account_id = account.respond_to?(:local_id) ? account.local_id : account.id
find_course = lambda do |sis|
  Course.where(sis_source_id: sis).where.not(workflow_state: "deleted").first or
    abort "No course with SIS id #{sis}. Apply it first (staging.sh inject, or tools/apply-example-course.sh)."
end

names.each do |tier|
  spec = tiers.fetch(tier)
  courses = Array(spec["courses"]).map { |sis| [sis, find_course.call(sis)] }
  state = spec.fetch("enrollment", "active")
  abort "#{tier}: enrollment must be active or concluded" unless %w[active concluded].include?(state)

  (1..count).each do |i|
    login = format("test-%s-%02d", tier, i)
    name = format("Test %s %02d", tier.tr("-", " ").capitalize, i)
    pseudonym = Pseudonym.active.where(account_id: account_id).find_by(unique_id: login)
    made = pseudonym.nil?
    if made
      user = User.create!(name: name, sortable_name: name)
      pseudonym = user.pseudonyms.build(unique_id: login, sis_user_id: login)
      pseudonym.account_id = account_id
      pseudonym.password = pseudonym.password_confirmation = password
      pseudonym.save!
      user.register! unless user.registered?
    else
      user = pseudonym.user
      pseudonym.password = pseudonym.password_confirmation = password
      pseudonym.save!
    end

    wanted = courses.map { |_, c| c.id }
    # Leave courses the tier no longer lists
    user.enrollments.where(type: "StudentEnrollment").where.not(course_id: wanted)
        .where.not(workflow_state: "deleted").each(&:destroy)
    courses.each do |_, course|
      e = course.student_enrollments.where(user_id: user.id).where.not(workflow_state: "deleted").first
      e ||= course.enroll_student(user, enrollment_state: "active", allow_multiple_enrollments: false)
      if state == "concluded"
        e.conclude unless e.workflow_state == "completed"
      elsif e.workflow_state != "active"
        e.workflow_state = "active"
        e.save!
      end
    end

    puts "ROW=" + JSON.generate(login: login, tier: tier, made: made, courses: courses.map(&:first),
                                enrollment: state, avatar_minutes: spec.fetch("avatar_minutes", 0))
  end
end

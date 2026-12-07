require 'hashdiff'
require 'zip'

namespace :repos do
  def s(condition)
    condition && 'Y'.green || 'N'.blue
  end

  def i(integer)
    integer.nonzero? && integer.to_s.green || integer.to_s.blue
  end

  def non_default_or_pull_or_upstream_or_excluded_branches(repo)
    exclusions = Set.new((ENV['EXCLUDE'] || '').split(','))

    pulls = repo.rels[:pulls].get.data.map{ |pull| pull.head.ref }

    # In forks, we maintain a reference to the upstream master branch.
    if repo.fork && %w(open_contracting opencontracting).include?(repo.default_branch)
      exclusions << 'master'
    end

    if extension?(repo.name, profiles: false, templates: false) && repo.default_branch == '1.1'
      exclusions << '1.2'
    end

    repo.rels[:branches].get.data.reject do |branch|
      branch.name == repo.default_branch || pulls.include?(branch.name) || exclusions.include?(branch.name)
    end
  end

  desc 'Lists open and dismissed vulnerabilities'
  task :vulnerabilities do
    repos.each do |repo|
      # vulnerabilityAlerts at https://docs.github.com/en/graphql/reference/objects#repository
      # https://docs.github.com/en/graphql/reference/objects#repositoryvulnerabilityalert
      query = %({
        repository(name: "#{repo.name}", owner: "#{repo.owner.login}") {
          vulnerabilityAlerts(first: 100) {
            nodes {
              fixedAt
              dismissComment
              dismissReason
              dismissedAt
              autoDismissedAt
              securityVulnerability {
                package {
                  name
                }
              }
            }
          }
        }
      })
      nodes = graphql(query).dig(:repository, :vulnerabilityAlerts, :nodes).reject do |node|
        node[:fixedAt] || node[:autoDismissedAt]
      end
      if nodes.any?
        puts "#{repo.full_name}"
        rows = nodes.map do |node|
          [node.dig(:securityVulnerability, :package, :name), node[:dismissedAt], node[:dismissReason], node[:dismissComment]]
        end
        rows.uniq.each do |package_name, dismissed_at, reason, comment|
          puts "- #{package_name.ljust(25)} #{dismissed_at}  #{reason}  #{comment}"
        end
      end
    end
  end

  desc 'Lists open code scanning alerts'
  task :code_scanning do
    client.auto_paginate = true

    organizations.each do |organization|
      client.list_code_scanning_alerts_for_org(organization, state: 'open', per_page: 100, accept: 'application/vnd.github+json').each do |alert|
        puts "#{alert.rule.severity.upcase.ljust(7).red} #{alert.updated_at.to_s[0..9]} #{alert.repository.name}:#{alert.most_recent_instance.location.path.yellow} #{alert.rule.id} #{alert.html_url}"
      end
    end

    puts '---'

    organizations.each do |organization|
      client.list_code_scanning_alerts_for_org(organization, state: 'dismissed', per_page: 100, accept: 'application/vnd.github+json').each do |alert|
        puts "#{alert.rule.severity.upcase.ljust(7).yellow} #{alert.dismissed_at.to_s[0..9]} #{alert.repository.name} #{alert.rule.id} #{alert.html_url} #{alert.dismissed_reason} (#{alert.dismissed_comment})"
      end
    end
  end

  # bundle exec rake repos:workflow_runs ORGS=open-contracting workflow=lint.yml start=2025-03-14 end=2025-03-15 grep=changed-files
  desc 'Lists workflow runs'
  task :workflow_runs do
    repos.each do |repo|
      begin
        seen = false
        client.workflow_runs(repo.full_name, ENV.fetch('workflow'), created: "#{ENV.fetch('start')}..#{ENV.fetch('end')}")[:workflow_runs].each do |run|
          lines = []
          urls = Set.new

          Zip::File.open_buffer(run.rels[:logs].get.data) do |zip|
            zip.each do |entry|
              if entry.file?
                entry.get_input_stream.read.each_line do |line|
                  if line.include?(ENV.fetch('grep'))
                    lines << line
                    urls << run.html_url
                  end
                end
              end
            end
          end

          if lines.any?
            if !seen
              puts repo.full_name.yellow
              seen = true
            end
            puts urls.to_a
            puts lines
          end
        end
      rescue Octokit::NotFound
      end
    end
  end

  desc 'Lists repositories with unexpected, old branches'
  task :branches do
    repos.each do |repo|
      branches = non_default_or_pull_or_upstream_or_excluded_branches(repo)

      if branches.any?
        puts "#{repo.html_url}/branches/all"
        puts "  #{branches.size}: #{branches.map(&:name).join(' ')}"
      end
    end
  end

  desc 'Lists extension repositories with missing template content'
  task :readmes do
    template = <<-END
## Issues

Report issues for this extension in the [ocds-extensions repository](https://github.com/open-contracting/ocds-extensions/issues), putting the extension's name in the issue's title.
    END

    repos.each do |repo|
      if extension?(repo.name, profiles: false, templates: false) && !Base64.decode64(client.readme(repo.full_name).content)[template]
        puts "#{repo.html_url}#readme #{'missing content'.bold}"
      end
    end
  end

  desc 'Lists missing or unexpected licenses'
  task :licenses do
    license_overrides = {
      'software-development-handbook:other' => 'other:cc-by-4.0',
      'standard-development-handbook:other' => 'other:cc-by-4.0',
    }
    language_overrides = {
      'extension-explorer:SCSS' => 'Python',
      'pelican-frontend:Vue' => 'Python',
    }

    repos.partition{ |repo| extension?(repo.name) }.each_with_index do |set, i|
      puts
      licenses = {}
      set.each do |repo|
        license = repo.license&.key.to_s
        language = repo.language.to_s
        license = license_overrides.fetch("#{repo.name}:#{license}", license)
        language = language_overrides.fetch("#{repo.name}:#{language}", language)
        licenses[license] ||= {}
        licenses[license][language] ||= []
        licenses[license][language] << repo
      end

      licenses.sort.each do |license, languages|
        # Extensions, profiles and templates are expected to be Apache 2.0.
        if i.zero? && license == 'apache-2.0'
          next
        end

        printed_license = false

        languages.sort.each do |language, repos|
          if i.nonzero? && (
            # https://blog.opensource.org/the-most-popular-licenses-for-each-language-2023/
            license == 'mit' && ['JavaScript', 'Ruby', 'Rust', 'TypeScript'].include?(language) ||
            # https://github.com/django/django/blob/main/LICENSE
            # https://github.com/jupyter/notebook/blob/main/LICENSE
            # https://github.com/pallets/click/blob/main/LICENSE.rst
            # https://github.com/pallets/flask/blob/main/LICENSE.rst
            license == 'bsd-3-clause' && ['Jupyter Notebook', 'Python'].include?(language) ||
            # https://en.wikipedia.org/wiki/Robot_Framework
            # https://en.wikipedia.org/wiki/Salt_(software)
            license == 'apache-2.0' && ['RobotFramework', 'SaltStack'].include?(language)
          )
            next
          end

          repos = repos.reject do |repo|
            # Standard documentation.
            license == 'apache-2.0' && ['standard', 'infrastructure', 'extension_registry', 'ocds-extensions-translations'].include?(repo.name) ||
            # Forks, excluding manuals, can use upstream license.
            repo.fork && !repo.name.end_with?('-manual') ||
            # Archived and private repositories can have no license.
            license.empty? && (repo.archived || repo.private)
          end

          if !printed_license && !repos.empty?
            if license.empty?
              puts 'missing'.bold
            else
              puts license.bold
            end
            printed_license = true
          end

          repos.each do |repo|
            line = repo.html_url
            if !language.empty?
              line << " (#{language})"
            end
            puts line
          end
        end
      end
    end
  end

  desc 'Lists repository descriptions'
  task :descriptions do
    repos.partition{ |repo| extension?(repo.name) }.each do |set|
      puts
      set.each do |repo|
        puts "#{repo.html_url}\n- #{repo.description}"
      end
    end
  end

  desc 'Lists non-extension, non-Rust releases'
  task :releases do
    expected_extension_tags = Set.new(['ppp', 'v1.1', 'v1.1.1', 'v1.1.3', 'v1.1.4', 'v1.1.5'])

    repos.each do |repo|
      if repo.language == 'Rust'
        next
      end
      data = repo.rels[:releases].get.data
      if extension?(repo.name)
        data.reject!{ |datum| expected_extension_tags.include?(datum.tag_name) }
      end
      if data.any?
        puts "#{repo.html_url}/releases"
        data.each do |datum|
          puts "- #{datum.tag_name}: #{datum.name}"
        end
      end
    end
  end

  desc 'Lists secrets'
  task :secrets do
    repos.each do |repo|
      data = client.list_actions_secrets(repo.full_name).secrets.map(&:name)
      # Ignore OCDS documentation secrets.
      if data.any? && data != ['ELASTICSEARCH_PASSWORD', 'PRIVATE_KEY']
        puts "#{repo.html_url}/settings/secrets/actions"
        data.each do |datum|
          puts "- #{datum}"
        end
      end
    end
  end

  desc 'Lists non-ReadTheDocs webhooks'
  task :webhooks do
    repos.each do |repo|
      data = repo.rels[:hooks].get.data.reject do |datum|
        datum.config.url[%r{\A(https://(app\.)?readthedocs.org/api/v2/webhook/)}]
      end
      if data.any?
        puts "#{repo.html_url}/settings/hooks"
        data.each do |datum|
          puts "- #{datum.name} #{datum.config.url}"
        end
      end
    end
  end

  desc 'Lists repositories with number of issues, PRs, branches, milestones and whether wiki, pages, issues, projects are enabled'
  task :status do
    format = '%-110s  %12s  %11s  %11s  %11s  %11s  %s  %s  %s  %s  %s'

    REPOSITORY_CATEGORIES.each do |heading, condition|
      puts

      # Number of open [I]ssues
      # Number of open [P]ull requests
      # Number of [B]ranches, excluding default, pull, upstream, excluded branches
      # Number of open [M]ilestones
      # Number of open p[R]ojects
      # Whether the repo has a [W]iki
      # Whether the repo has GitHub [P]ages
      # Whether the repo has [I]ssues enabled
      # Whether the repo has [P]rojects enabled
      # The top contributor outside OCP (e.g. to decide who to contact)
      puts '%-110s   %s  %s  %s  %s  %s  %s  %s  %s  %s  %s' % [heading.upcase, '#I', '#P', '#B', '#M', '#R', 'W', 'P', 'I', 'P', 'C']

      repos.select(&condition).sort{ |a, b|
        if a.open_issues == b.open_issues
          a.name <=> b.name
        else
          a.open_issues <=> b.open_issues
        end
      }.each do |repo|
        if repo.archived
          next
        end

        pull_requests = repo.rels[:pulls].get.data.size

        top_contributor = repo.rels[:contributors].get.data
        if top_contributor.empty?
          # Occurs if the repository has no commits.
          top_contributor = nil
        else
          # At time of writing, I'm the top contributor on most repositories, which is not useful information.
          top_contributor = repo.rels[:contributors].get.data.find do |contributor|
            !['jpmckinney', 'yolile'].include?(contributor.login) && !contributor.login.end_with?('[bot]')
          end
        end

        projects = repo.has_projects ? open_projects_count(repo) : 0

        puts format % [
          "#{repo.html_url}/issues",
          i(repo.open_issues - pull_requests),
          i(pull_requests),
          i(non_default_or_pull_or_upstream_or_excluded_branches(repo).size),
          i(repo.rels[:milestones].get.data.size),
          i(projects),
          s(repo.has_wiki),
          s(repo.has_pages),
          s(repo.has_issues),
          s(repo.has_projects),
          top_contributor && top_contributor.login,
        ]
      end
    end
  end

  desc 'Lists web traffic statistics over past two weeks'
  task :traffic do
    data = {}

    repos.each do |repo|
      data[repo.name] = client.views(repo.full_name, per: 'week', accept: 'application/vnd.github.spiderman-preview') # traffic
    end

    data.sort{ |a, b|
      if a[1].uniques == b[1].uniques
        b[1].count <=> a[1].count
      else
        b[1].uniques <=> a[1].uniques
      end
    }.partition{ |name, _| !extension?(name) }.each do |set|
      puts
      set.each do |name, datum|
        puts '%-45s %3d uniques %3d views' % [name, datum.uniques, datum.count]
      end
    end
  end

  desc "Lists repositories whose required status checks don't match GitHub Actions workflows, or whose default branch allows deletion or force pushes"
  task :status_checks do
    # The job id that each reusable workflow is called from, so that each reports a distinct context.
    job_ids = {
      'lint.yml' => 'lint',
      'shell.yml' => 'shell',
      'spellcheck.yml' => 'spellcheck',
      'js.yml' => 'js',
      'ci-profile.yml' => 'ci',
      'i18n-babel.yml' => 'i18n',
      'i18n-django.yml' => 'i18n',
    }

    repos.each do |repo|
      next if repo.archived

      expected = Set.new
      messages = []

      begin
        entries = client.contents(repo.full_name, path: '.github/workflows')
      rescue Octokit::NotFound
        entries = []
      end

      entries.each do |entry|
        document = YAML.safe_load(read_github_file(repo.full_name, entry.path))

        # "on" is a YAML boolean. A workflow reports on a pull request head only if it runs on that event.
        on = document[true]
        on = {on => nil} if on.is_a?(String)
        on = on.to_h { |event| [event, nil] } if on.is_a?(Array)
        next unless on.is_a?(Hash) && (on.key?('pull_request') || on.key?('pull_request_target'))

        document['jobs'].each do |id, job|
          shared_workflow = job['uses'].to_s[%r{\Aopen-contracting/\.github/\.github/workflows/([^@]+)@}, 1]

          if job_ids.key?(shared_workflow)
            # The context is "<caller job id> / <called job id>", so a caller's job id must match the convention.
            if id != job_ids[shared_workflow]
              messages << "#{entry.path}: rename the #{id} job to #{job_ids[shared_workflow]}"
            end
            expected << "#{job_ids[shared_workflow]} / build"
          elsif shared_workflow.nil? && id == 'build'
            expected << 'build'
          end
        end
      end

      begin
        rules = client.get("/repos/#{repo.full_name}/rules/branches/#{repo.default_branch}")
      rescue Octokit::Forbidden
        # GitHub Free has no rulesets for private repositories.
        puts "#{repo.html_url}/settings/rules #{'skipped (rulesets unavailable)'.yellow}"
        next
      end

      %w(deletion non_fast_forward).each do |type|
        messages << "missing #{type} rule" if rules.none? { |rule| rule.type == type }
      end

      actual = rules.select { |rule|
        rule.type == 'required_status_checks'
      }.flat_map { |rule|
        rule.parameters.required_status_checks.map(&:context)
      }.to_set

      missing = expected - actual
      messages << "missing #{missing.sort.join(', ')}" if missing.any?

      # Contexts from other jobs, like a matrix job or a release job, are managed per repository.
      extra = actual.select { |context| context == 'build' || job_ids.value?(context.split(' / ').first) }.to_set - expected
      messages << "extra #{extra.sort.join(', ')}" if extra.any?

      if messages.any?
        puts "#{repo.html_url}/settings/rules #{messages.join(' | ').bold}"
      end

      print '.'
    end
  end
end

/*  Copyright (C) 2011, 2012, 2013, 2014, 2015, 2016, 2017, 2018, 2020, 2021, 2023, 2024, 2025  Vladimir Panteleev <vladimir@thecybershadow.net>
 *
 *  This program is free software: you can redistribute it and/or modify
 *  it under the terms of the GNU Affero General Public License as
 *  published by the Free Software Foundation, either version 3 of the
 *  License, or (at your option) any later version.
 *
 *  This program is distributed in the hope that it will be useful,
 *  but WITHOUT ANY WARRANTY; without even the implied warranty of
 *  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 *  GNU Affero General Public License for more details.
 *
 *  You should have received a copy of the GNU Affero General Public License
 *  along with this program.  If not, see <http://www.gnu.org/licenses/>.
 */

/// Handling/routing of HTTP requests and global HTML structure.
module dfeed.web.web.request;

import std.algorithm.iteration : map, filter, map;
import std.algorithm.searching : startsWith, canFind, skipOver, endsWith, findSplit;
import std.array : split, join, array, replace;
import std.conv : to, text;
import std.exception : enforce;
import std.file : readText;
import std.format : format;
import std.functional : not;
import std.string : indexOf;
import std.uni : icmp, toLower;

import dfeed.common;
import dfeed.paths : resolveSiteFile, resolveStaticFileBase;
import dfeed.database : query;
import dfeed.groups : GroupInfo, groupHierarchy, getGroupInfoByUrl, getGroupInfo;
import dfeed.loc;
import dfeed.message : idToUrl, urlDecode, urlEncodeMessageUrl, getGroup;
import dfeed.sinks.messagedb : threadID, searchTerm;
import dfeed.sinks.subscriptions;
import dfeed.site : site;
import dfeed.sources.github;
import dfeed.web.list;
import dfeed.web.posting : postProcesses;
import dfeed.web.user : User, getUser;
import dfeed.web.web.config : config;
import dfeed.web.web.draft : getDraft, draftToPost, newPostDraft, newReplyDraft, autoSaveDraft;
import dfeed.web.web.page : html, NotFoundException, Redirect;
import dfeed.web.web.part.gravatar;
import dfeed.web.web.part.pager : getPageOffset, POSTS_PER_PAGE;
import dfeed.web.web.postinfo;
import dfeed.web.web.posting : discussionPostForm, discussionSend, discussionPostStatus;
import dfeed.web.web.site : putSiteNotice;
import dfeed.web.web.statics : optimizedPath, serveFile, makeBundle, staticPath, createBundles;
import dfeed.web.web.user;
import dfeed.web.web.view.feed : getFeed, getSubscriptionFeed, FEED_HOURS_DEFAULT, FEED_HOURS_MAX;
import dfeed.web.web.view.group : discussionGroup, discussionGroupNarrowIndex, discussionGroupThreaded, discussionGroupSplit, discussionGroupVSplit, discussionGroupSplitFromPost, discussionGroupVSplitFromPost;
import dfeed.web.web.view.index : discussionIndex;
import dfeed.web.web.view.login : discussionLoginForm, discussionRegisterForm, discussionLogin, discussionRegister;
import dfeed.web.web.view.moderation : discussionModeration, discussionModerationDeleted, deletePostApi, discussionFlagPage, discussionApprovePage, discussionUnbanByKeyPage;
import dfeed.web.web.view.post : discussionSplitPost, discussionVSplitPost, discussionSinglePost;
import dfeed.web.web.view.search : discussionSearch;
import dfeed.web.web.view.settings;
import dfeed.web.web.view.subscription : discussionSubscriptionPosts, discussionSubscriptionUnsubscribe;
import dfeed.web.web.view.thread : getPostAtThreadIndex, discussionThread, discussionFirstUnread;
import dfeed.web.web.view.userprofile : discussionUserProfile, lookupAuthorByHash;
import dfeed.web.web.view.widgets;

import ae.net.http.common : HttpRequest, HttpResponse, HttpStatusCode;
import ae.net.http.responseex : HttpResponseEx;
import ae.net.http.server : HttpServerConnection;
import ae.net.ietf.url : UrlParameters, decodeUrlParameters, encodeUrlParameter;
import ae.sys.data : Data;
import ae.utils.array;
import ae.utils.digest;
import ae.utils.exception;
import ae.utils.json : toJson;
import ae.utils.meta : I;
import ae.utils.regex : re, escapeRE;
import ae.utils.text.html : encodeHtmlEntities;

HttpRequest currentRequest;
string ip;

void onRequest(HttpRequest request, HttpServerConnection conn)
{
	conn.sendResponse(handleRequest(request, conn));
}

HttpResponse handleRequest(HttpRequest request, HttpServerConnection conn)
{
	currentRequest = request;
	auto response = new HttpResponseEx();

	ip = conn.remoteAddressStr(request);
	user = getUser(request.headers.get("Cookie", null));
	string[] cookies;
	scope(success)
	{
		if (!cookies)
			cookies = user.save();
		foreach (cookie; cookies)
			response.headers.add("Set-Cookie", cookie ~ "; SameSite=Lax");
	}

	string title;
	string[] breadcrumbs;
	string bodyClass = "narrowdoc";
	string returnPage = request.resource;
	html.clear();
	string[] tools, extraHeaders;
	string metaDescription = site.description ? site.description : site.name;
	string[string] jsVars;
	auto status = HttpStatusCode.OK;
	GroupInfo currentGroup; string currentThread; // for search

	Language userLanguage;
	try
		userLanguage = userSettings.language.to!Language;
	catch (Exception e)
	{
		userLanguage = detectLanguage(request.headers.get("Accept-Language", null));
		userSettings.language = userLanguage.to!string;
	}
	auto oldLanguage = withLanguage(userLanguage);

	// Redirect to canonical domain name
	auto host = request.headers.get("Host", "");
	host = request.headers.get("X-Forwarded-Host", host);
	if (host != site.host && host != "localhost" && site.host != "localhost" && ip != "127.0.0.1" && !request.resource.startsWith("/.well-known/acme-challenge/"))
		return response.redirect(site.proto ~ "://" ~ site.host ~ request.resource, HttpStatusCode.MovedPermanently);

	// Opt-in HTTPS redirect
	if (site.proto == "https"
		&& request.headers.get("X-Scheme", "") == "http"
		&& request.headers.get("Upgrade-Insecure-Requests", "0") == "1")
	{
		response.redirect("https://" ~ site.host ~ request.resource);
		response.headers.add("Vary", "Upgrade-Insecure-Requests");
		return response;
	}

	auto canonicalHeader =
		`<link rel="canonical" href="`~site.proto~`://`~site.host~request.resource~`"/>`;
	enum horizontalSplitHeaders =
		`<link rel="stylesheet" href="//fonts.googleapis.com/css?family=Open+Sans:400,600">`;

	void addMetadata(string description, string canonicalLocation, string image)
	{
		assert(title, "No title for metadata");

		if (!description)
			description = site.description ? site.description : site.name;

		if (!image)
			image = site.ogImage;

		metaDescription = description;

		auto canonicalURL = site.proto ~ "://" ~ site.host ~ canonicalLocation;

		extraHeaders ~= [
			`<meta property="og:title" content="` ~ encodeHtmlEntities(title) ~ `" />`,
			`<meta property="og:type" content="website" />`,
			`<meta property="og:url" content="` ~ encodeHtmlEntities(canonicalURL) ~ `" />`,
			`<meta property="og:image" content="` ~ encodeHtmlEntities(image) ~ `" />`,
			`<meta property="og:description" content="` ~ encodeHtmlEntities(description) ~ `" />`,
		];
	}

	try
	{
		auto pathStr = request.resource;
		enforce(pathStr.startsWith('/'), _!"Invalid path");
		UrlParameters parameters;
		if (pathStr.indexOf('?') >= 0)
		{
			auto p = pathStr.indexOf('?');
			parameters = decodeUrlParameters(pathStr[p+1..$]);
			pathStr = pathStr[0..p];
		}
		auto path = pathStr[1..$].split("/");
		if (!path.length) path = [""];
		auto pathX = path[1..$].join("%2F"); // work around Apache bug

		switch (path[0])
		{
			// Obsolete "/discussion/" prefix
			case "discussion":
				return response.redirect(request.resource["/discussion".length..$], HttpStatusCode.MovedPermanently);

			case "":
				// Handle redirects from pnews

				// Abort on redirect from URLs with unsupported features.
				// Only search engines would be likely to hit these.
				if ("path" in parameters || "mid" in parameters)
					throw new NotFoundException(_!"Legacy redirect - unsupported feature");

				// Redirect to our URL scheme
				string redirectGroup, redirectNum;
				if ("group" in parameters)
					redirectGroup = parameters["group"];
				if ("art_group" in parameters)
					redirectGroup = parameters["art_group"];
				if ("artnum" in parameters)
					redirectNum = parameters["artnum"];
				if ("article_id" in parameters)
					redirectNum = parameters["article_id"];
				if (redirectGroup && redirectNum)
				{
					foreach (string id; query!"SELECT `ID` FROM `Groups` WHERE `Group`=? AND `ArtNum`=?".iterate(redirectGroup, redirectNum))
						return response.redirect(idToUrl(id), HttpStatusCode.MovedPermanently);
					throw new NotFoundException(_!"Legacy redirect - article not found");
				}
				else
				if (redirectNum)
				{
					string[] ids;
					foreach (string id; query!"SELECT `ID` FROM `Groups` WHERE `ArtNum`=?".iterate(redirectNum))
						ids ~= id;
					if (ids.length == 1)
						return response.redirect(idToUrl(ids[0]), HttpStatusCode.MovedPermanently);
					else
					if (ids.length > 1)
						throw new NotFoundException(_!"Legacy redirect - ambiguous artnum (group parameter missing)");
					else
						throw new NotFoundException(_!"Legacy redirect - article not found");
				}
				else
				if (redirectGroup)
					return response.redirect("/group/" ~ redirectGroup, HttpStatusCode.MovedPermanently);

				if (request.resource != "/")
					return response.redirect("/");

				title = "Index";
				//breadcrumbs ~= `<a href="/">Forum Index</a>`;
				extraHeaders ~= `<link rel="alternate" type="application/atom+xml" title="` ~ _!`New posts` ~ `" href="/feed/posts" />`;
				extraHeaders ~= `<link rel="alternate" type="application/atom+xml" title="` ~ _!`New threads` ~ `" href="/feed/threads" />`;
				addMetadata(null, "/", null);
				putSiteNotice();
				discussionIndex();
				break;
			case "group":
			{
				enforce(path.length > 1, _!"No group specified");
				string groupUrlName = path[1];

				foreach (groupInfo; groupHierarchy.map!(set => set.groups).join)
					if (groupInfo.urlAliases.canFind(groupUrlName))
						throw new Redirect("/group/" ~ groupInfo.urlName);
				foreach (groupInfo; groupHierarchy.map!(set => set.groups).join)
					if (groupInfo.urlAliases.canFind!(not!icmp)(groupUrlName))
						throw new Redirect("/group/" ~ groupInfo.urlName);

				int page = to!int(parameters.get("page", "1"));
				string pageStr = page==1 ? "" : " " ~ _!"(page %d)".format(page);
				auto groupInfo = currentGroup = getGroupInfoByUrl(groupUrlName);
				enforce(groupInfo, _!"Unknown group");
				title = _!"%s group index".format(groupInfo.publicName) ~ pageStr;
				breadcrumbs ~= `<a href="/group/`~encodeHtmlEntities(groupUrlName)~`">` ~ encodeHtmlEntities(groupInfo.publicName) ~ `</a>` ~ pageStr;
				putSiteNotice();
				if (groupInfo.notice)
					html.put(`<div class="forum-notice">`, groupInfo.notice, `</div>`);
				auto viewMode = userSettings.groupViewMode;
				if (viewMode == "basic")
					discussionGroup(groupInfo, page);
				else
				if (viewMode == "narrow-index")
					discussionGroupNarrowIndex(groupInfo, page);
				else
				if (viewMode == "threaded")
					discussionGroupThreaded(groupInfo, page);
				else
				if (viewMode == "horizontal-split")
				{
					discussionGroupSplit(groupInfo, page);
					extraHeaders ~= horizontalSplitHeaders;
				}
				else
					discussionGroupVSplit(groupInfo, page);
				extraHeaders ~= `<link rel="alternate" type="application/atom+xml" title="` ~ _!`New posts on` ~ ` `~encodeHtmlEntities(groupInfo.publicName)~`" href="/feed/posts/`~encodeHtmlEntities(groupInfo.urlName)~`" />`;
				extraHeaders ~= `<link rel="alternate" type="application/atom+xml" title="` ~ _!`New threads on` ~ ` `~encodeHtmlEntities(groupInfo.publicName)~`" href="/feed/threads/`~encodeHtmlEntities(groupInfo.urlName)~`" />`;
				addMetadata(groupInfo.description, "/group/" ~ groupInfo.urlName, null);
				break;
			}
			case "thread":
			{
				enforce(path.length > 1, _!"No thread specified");
				int page = to!int(parameters.get("page", "1"));
				string threadID = '<' ~ urlDecode(pathX) ~ '>';

				auto firstPostUrl = idToUrl(getPostAtThreadIndex(threadID, getPageOffset(page, POSTS_PER_PAGE)));
				auto viewMode = userSettings.groupViewMode;
				if (viewMode != "basic" && viewMode != "narrow-index")
					html.put(`<div class="forum-notice">` ~ _!"Viewing thread in basic view mode \&ndash; click a post's title to open it in %s view mode".format(viewModeName(viewMode)).encodeHtmlEntities() ~ `</div>`);
				returnPage = firstPostUrl;

				string pageStr = page==1 ? "" : " " ~ format(_!"(page %d)", page);
				GroupInfo groupInfo;
				string subject, authorEmail;
				discussionThread(threadID, page, groupInfo, subject, authorEmail, viewMode == "basic" || viewMode == "narrow-index");
				enforce(groupInfo, _!"Unknown group");
				title = subject ~ pageStr;
				currentGroup = groupInfo;
				currentThread = threadID;
				breadcrumbs ~= `<a href="/group/` ~encodeHtmlEntities(groupInfo.urlName)~`">` ~ encodeHtmlEntities(groupInfo.publicName) ~ `</a>`;
				breadcrumbs ~= `<a href="/thread/`~encodeHtmlEntities(pathX)~`">` ~ encodeHtmlEntities(subject) ~ `</a>` ~ pageStr;
				extraHeaders ~= canonicalHeader; // Google confuses /post/ URLs with threads
				addMetadata(null, idToUrl(threadID, "thread"), gravatar(authorEmail, gravatarMetaSize));
				break;
			}
			case "post":
				enforce(path.length > 1, _!"No post specified");
				string id = '<' ~ urlDecode(pathX) ~ '>';

				// Normalize URL encoding to allow JS to find message by URL
				if (urlEncodeMessageUrl(urlDecode(pathX)) != pathX)
					return response.redirect(idToUrl(id));

				auto viewMode = userSettings.groupViewMode;
				if (viewMode == "basic" || viewMode == "narrow-index")
					return response.redirect(resolvePostUrl(id));
				else
				if (viewMode == "threaded")
				{
					string subject, authorEmail;
					discussionSinglePost(id, currentGroup, subject, authorEmail, currentThread);
					title = subject;
					breadcrumbs ~= `<a href="/group/` ~encodeHtmlEntities(currentGroup.urlName)~`">` ~ encodeHtmlEntities(currentGroup.publicName) ~ `</a>`;
					breadcrumbs ~= `<a href="/post/`~encodeHtmlEntities(pathX)~`">` ~ encodeHtmlEntities(subject) ~ `</a> ` ~ _!`(view single post)`;
					addMetadata(null, idToUrl(id), gravatar(authorEmail, gravatarMetaSize));
					break;
				}
				else
				{
					int page;
					if (viewMode == "horizontal-split")
						discussionGroupSplitFromPost(id, currentGroup, page, currentThread);
					else
						discussionGroupVSplitFromPost(id, currentGroup, page, currentThread);

					string pageStr = page==1 ? "" : " " ~ format(_!"(page %d)", page);
					title = _!"%s group index".format(currentGroup.publicName) ~ pageStr;
					breadcrumbs ~= `<a href="/group/`~encodeHtmlEntities(currentGroup.urlName)~`">` ~ encodeHtmlEntities(currentGroup.publicName) ~ `</a>` ~ pageStr;
					extraHeaders ~= horizontalSplitHeaders;
					addMetadata(null, idToUrl(id), null);
					break;
				}
			case "raw":
			{
				enforce(path.length > 1, _!"Invalid URL");
				auto post = getPostPart('<' ~ urlDecode(path[1]) ~ '>', array(map!(to!uint)(path[2..$])));
				enforce(post, _!"Post not found");
				if (!post.data && post.error)
					throw new Exception(post.error);
				if (post.fileName)
					//response.headers["Content-Disposition"] = `inline; filename="` ~ post.fileName ~ `"`;
					response.headers["Content-Disposition"] = `attachment; filename="` ~ post.fileName ~ `"`; // "
				else
					// TODO: separate subdomain for attachments
					response.headers["Content-Disposition"] = `attachment; filename="raw"`;
				return response.serveData(Data(post.data), post.mimeType ? post.mimeType : "application/octet-stream");
			}
			case "source":
			{
				enforce(path.length > 1, _!"Invalid URL");
				auto message = getPostSource('<' ~ urlDecode(path[1]) ~ '>');
				if (message is null)
				{
					auto slug = urlDecode(path[1]);
					if (slug.skipOver("draft-") && slug.endsWith("@" ~ site.host))
					{
						auto did = slug.skipUntil("@");
						auto draft = getDraft(did);
						auto post = draftToPost(draft);
						post.compile();
						message = post.message;
					}
				}
				enforce(message !is null, _!"Post not found");
				return response.serveData(Data(message), "text/plain");
			}
			case "split-post":
				enforce(path.length > 1, _!"No post specified");
				discussionSplitPost('<' ~ urlDecode(pathX) ~ '>');
				return response.serveData(cast(string)html.get());
			case "vsplit-post":
				enforce(path.length > 1, _!"No post specified");
				discussionVSplitPost('<' ~ urlDecode(pathX) ~ '>');
				return response.serveData(cast(string)html.get());
		/+
			case "set":
			{
				if (parameters.get("secret", "") != userSettings.secret)
					throw new Exception("XSRF secret verification failed. Are your cookies enabled?");

				foreach (name, value; parameters)
					if (name != "url" && name != "secret")
						user.set(name, value); // TODO: is this a good idea?

				if ("url" in parameters)
					return response.redirect(parameters["url"]);
				else
					return response.serveText("OK");
			}
		+/
			case "mark-unread":
			{
				enforce(path.length > 1, _!"No post specified");
				auto post = getPostInfo('<' ~ urlDecode(pathX) ~ '>');
				enforce(post, _!"Post not found");
				user.setRead(post.rowid, false);
				return response.serveText("OK");
			}
			case "first-unread":
			{
				enforce(path.length > 1, _!"No thread specified");
				return response.redirect(discussionFirstUnread('<' ~ urlDecode(pathX) ~ '>'));
			}
			case "newpost":
			{
				enforce(path.length > 1, _!"No group specified");
				string groupUrlName = path[1];
				currentGroup = getGroupInfoByUrl(groupUrlName).enforce(_!"No such group");
				title = _!"Posting to %s".format(currentGroup.publicName);
				breadcrumbs ~= `<a href="/group/`~encodeHtmlEntities(currentGroup.urlName)~`">` ~ encodeHtmlEntities(currentGroup.publicName) ~ `</a>`;
				breadcrumbs ~= `<a href="/newpost/`~encodeHtmlEntities(currentGroup.urlName)~`">` ~ _!`New thread` ~ `</a>`;
				if (discussionPostForm(newPostDraft(currentGroup, parameters)))
					bodyClass ~= " formdoc";
				break;
			}
			case "reply":
			{
				enforce(path.length > 1, _!"No post specified");
				auto post = getPost('<' ~ urlDecode(pathX) ~ '>');
				enforce(post, _!"Post not found");
				title = _!`Replying to "%s"`.format(post.subject); // "
				currentGroup = post.getGroup();
				enforce(currentGroup, _!"Unknown group");
				currentThread = post.threadID;
				breadcrumbs ~= `<a href="/group/`~encodeHtmlEntities(currentGroup.urlName)~`">` ~ encodeHtmlEntities(currentGroup.publicName) ~ `</a>`;
				breadcrumbs ~= `<a href="` ~ encodeHtmlEntities(idToUrl(post.id)) ~ `">` ~ encodeHtmlEntities(post.subject) ~ `</a>`;
				breadcrumbs ~= `<a href="/reply/`~pathX~`">` ~ _!`Post reply` ~ `</a>`;
				if (discussionPostForm(newReplyDraft(post)))
					bodyClass = "formdoc";
				break;
			}
			case "send":
			{
				enforce(request.method == "POST", _!"No post form submitted. Please click \"Back\" in your web browser to navigate back to the posting form, and resubmit it.");
				auto postVars = request.decodePostData();
				auto redirectTo = discussionSend(postVars, request.headers);
				if (redirectTo)
					return response.redirect(redirectTo);

				breadcrumbs ~= title = _!`Posting`;
				bodyClass ~= " formdoc";
				break;
			}
			case "posting":
			{
				enforce(path.length > 1, _!"No post ID specified");
				auto pid = pathX;
				if (pid in postProcesses)
				{
					bool refresh, form;
					string redirectTo;
					discussionPostStatus(postProcesses[pid], refresh, redirectTo, form);
					if (refresh)
						response.setRefresh(1, redirectTo);
					if (form)
					{
						breadcrumbs ~= title = _!`Posting`;
						bodyClass ~= " formdoc";
					}
					else
						breadcrumbs ~= title = _!`Posting status`;
				}
				else
				{
					auto draftID = pid;
					foreach (string id; query!"SELECT [ID] FROM [Drafts] WHERE [PostID]=?".iterate(pid))
						draftID = id;
					discussionPostForm(getDraft(draftID));
					title = _!"Composing message";
				}
				break;
			}
			case "auto-save":
			{
				auto postVars = request.decodePostData();
				if (postVars.get("secret", "") != userSettings.secret)
					throw new Exception(_!"XSRF secret verification failed");
				autoSaveDraft(postVars);
				return response.serveText("OK");
			}
			case "subscribe":
			{
				enforce(path.length > 1, _!"No post specified");
				enforce(user.isLoggedIn(), _!"Please log in to do that");
				auto id = '<' ~ urlDecode(pathX) ~ '>';
				Subscription threadSubscription;
				foreach (subscription; getUserSubscriptions(user.getName()))
					if (auto threadTrigger = cast(ThreadTrigger)subscription.trigger)
						if (threadTrigger.threadID == id)
						{
							threadSubscription = subscription;
							break;
						}
				if (!threadSubscription.trigger)
					threadSubscription = createSubscription(user.getName(), "thread", ["trigger-thread-id" : id]);
				title = _!"Subscribe to thread";
				discussionSubscriptionEdit(threadSubscription);
				break;
			}
			case "subscription-posts":
			{
				enforce(path.length > 1, _!"No subscription specified");
				int page = to!int(parameters.get("page", "1"));
				breadcrumbs ~= _!"View subscription";
				discussionSubscriptionPosts(urlDecode(pathX), page, title);
				break;
			}
			case "subscription-feed":
			{
				enforce(path.length > 1, _!"No subscription specified");
				return getSubscriptionFeed(urlDecode(pathX)).getResponse(request);
			}
			case "subscription-unsubscribe":
			{
				enforce(path.length > 1, _!"No subscription specified");
				title = _!"Unsubscribe";
				discussionSubscriptionUnsubscribe(urlDecode(pathX));
				break;
			}
			case "search":
			{
				breadcrumbs ~= title = _!"Search";
				discussionSearch(parameters);
				break;
			}
			case "user":
			{
				enforce(path.length > 1, _!"No user specified");
				string profileHash = pathX;
				string author;
				discussionUserProfile(profileHash, title, author);
				breadcrumbs ~= _!"Users";
				breadcrumbs ~= `<a href="/user/` ~ encodeHtmlEntities(profileHash) ~ `">` ~ encodeHtmlEntities(author) ~ `</a>`;
				break;
			}
			case "subscribe-user":
			{
				enforce(path.length > 1, _!"No user specified");
				enforce(user.isLoggedIn(), _!"Please log in to do that");
				string profileHash = pathX;
				auto authorInfo = lookupAuthorByHash(profileHash);
				enforce(authorInfo[0] !is null, _!"User not found");
				string authorName = authorInfo[0];
				string authorEmail = authorInfo[1];

				// Create a content subscription with author name and email filters prefilled
				// Use regex mode with escaped strings for exact matching
				auto subscription = createSubscription(user.getName(), "content", [
					"trigger-content-author-name-enabled" : "on",
					"trigger-content-author-name-match-type" : "regex",
					"trigger-content-author-name-case-sensitive" : "on",
					"trigger-content-author-name-str" : "^" ~ authorName.escapeRE ~ "$",
					"trigger-content-author-email-enabled" : "on",
					"trigger-content-author-email-match-type" : "regex",
					"trigger-content-author-email-case-sensitive" : "on",
					"trigger-content-author-email-str" : "^" ~ authorEmail.escapeRE ~ "$",
				]);
				title = _!"Subscribe to user";
				discussionSubscriptionEdit(subscription);
				break;
			}
			case "delete":
			case "dodelete":
				return response.redirect("/moderate/" ~ path[1..$].join("/"));
			case "moderate":
			{
				enforce(user.getLevel() >= User.Level.canModerate, _!"You are not a moderator");
				enforce(path.length > 1, _!"No post specified");
				auto messageID = '<' ~ urlDecode(pathX) ~ '>';
				auto post = getPost(messageID);
				if (post)
				{
					title = _!`Moderating post "%s"`.format(post.subject); // "
					breadcrumbs ~= `<a href="` ~ encodeHtmlEntities(idToUrl(post.id)) ~ `">` ~ encodeHtmlEntities(post.subject) ~ `</a>`;
					breadcrumbs ~= `<a href="/moderate/`~pathX~`">` ~ _!`Moderate post` ~ `</a>`;
					discussionModeration(post, request.method == "POST" ? request.decodePostData() : UrlParameters.init);
				}
				else
				{
					title = _!`Post not found`;
					breadcrumbs ~= `<a href="/moderate/`~pathX~`">` ~ _!`Post not found` ~ `</a>`;
					discussionModerationDeleted(messageID);
				}
				bodyClass ~= " formdoc";
				break;
			}
			case "api-delete":
			{
				enforce(config.apiSecret.length, "No API secret configured");
				enforce(parameters.get("secret", null) == config.apiSecret, "Incorrect secret");
				enforce(path.length == 3, "Invalid URL");
				auto group = path[1];
				auto id = path[2].to!int;
				deletePostApi(group, id);
				return response.serveText(html.get().idup);
			}
			case "flag":
			case "unflag":
			{
				enforce(user.getLevel() >= User.Level.canFlag, _!"You can't flag posts");
				enforce(path.length > 1, _!"No post specified");
				auto post = getPost('<' ~ urlDecode(pathX) ~ '>');
				enforce(post, _!"Post not found");
				title = _!`Flag "%s" by %s`.format(post.subject, post.author); // "
				breadcrumbs ~= `<a href="` ~ encodeHtmlEntities(idToUrl(post.id)) ~ `">` ~ encodeHtmlEntities(post.subject) ~ `</a>`;
				breadcrumbs ~= `<a href="/`~path[0]~`/`~pathX~`">` ~ _!`Flag post` ~ `</a>`;
				discussionFlagPage(post, path[0] == "flag", request.method == "POST" ? request.decodePostData() : UrlParameters.init);
				bodyClass ~= " formdoc";
				break;
			}
			case "approve-moderated-draft":
			{
				enforce(user.getLevel() >= User.Level.canApproveDrafts, _!"You can't approve moderated drafts");
				title = _!"Approving moderated draft";
				enforce(path.length == 2 || path.length == 3, _!"Invalid URL"); // Backwards compatibility with old one-click URLs
				auto draftID = path[1];
				discussionApprovePage(draftID, request.method == "POST" ? request.decodePostData() : UrlParameters.init);
				break;
			}
			case "unban":
			{
				enforce(user.getLevel() >= User.Level.canModerate, _!"You are not a moderator");
				title = _!"Unban by key";
				breadcrumbs ~= `<a href="/unban">` ~ _!`Unban by key` ~ `</a>`;
				auto key = path.length > 1 ? urlDecode(pathX) : parameters.get("key", "");
				discussionUnbanByKeyPage(key, request.method == "POST" ? request.decodePostData() : UrlParameters.init);
				bodyClass ~= " formdoc";
				break;
			}
			case "loginform":
			{
				discussionLoginForm(parameters);
				breadcrumbs ~= title = _!`Log in`;
				tools ~= `<a href="/registerform?url=__URL__">` ~ _!`Register` ~ `</a>`;
				returnPage = "/";
				break;
			}
			case "registerform":
			{
				discussionRegisterForm(parameters);
				breadcrumbs ~= title = _!`Registration`;
				tools ~= `<a href="/registerform?url=__URL__">` ~ _!`Register` ~ `</a>`;
				returnPage = "/";
				break;
			}
			case "login":
			{
				try
				{
					parameters = request.decodePostData();
					discussionLogin(parameters);
					return response.redirect(parameters.get("url", "/"));
				}
				catch (Exception e)
				{
					discussionLoginForm(parameters, e.msg);
					breadcrumbs ~= title = _!`Login error`;
					tools ~= `<a href="/registerform?url=__URL__">` ~ _!`Register` ~ `</a>`;
					returnPage = "/";
					break;
				}
			}
			case "register":
			{
				try
				{
					parameters = request.decodePostData();
					discussionRegister(parameters);
					return response.redirect(parameters.get("url", "/"));
				}
				catch (Exception e)
				{
					discussionRegisterForm(parameters, e.msg);
					breadcrumbs ~= title = _!`Registration error`;
					tools ~= `<a href="/registerform?url=__URL__">` ~ _!`Register` ~ `</a>`;
					returnPage = "/";
					break;
				}
			}
			case "logout":
			{
				enforce(user.isLoggedIn(), _!"Not logged in");
				user.logOut();
				if ("url" in parameters)
					return response.redirect(parameters["url"]);
				else
					return response.serveText("OK");
			}
			case "settings":
				breadcrumbs ~= title = _!"Settings";
				discussionSettings(parameters, request.method == "POST" ? request.decodePostData() : UrlParameters.init);
				break;
			case "change-password":
				breadcrumbs ~= _!"Settings";
				breadcrumbs ~= _!"Account";
				breadcrumbs ~= title = _!"Change Password";
				discussionChangePassword(request.method == "POST" ? request.decodePostData() : UrlParameters.init);
				break;
			case "export-account":
				breadcrumbs ~= _!"Settings";
				breadcrumbs ~= _!"Account";
				breadcrumbs ~= title = _!"Export Data";
				if (auto result = discussionExportAccount(request.method == "POST" ? request.decodePostData() : UrlParameters.init))
				{
					response.headers["Content-Disposition"] = "attachment; filename=%(%s%)"
						.format([user.getName ~ ".json"]);
					return response.serveJson(result);
				}
				break;
			case "delete-account":
				breadcrumbs ~= _!"Settings";
				breadcrumbs ~= _!"Account";
				breadcrumbs ~= title = _!"Delete Account";
				discussionDeleteAccount(request.method == "POST" ? request.decodePostData() : UrlParameters.init);
				break;
			case "help":
				breadcrumbs ~= title = _!"Help";
				html.put(readText(optimizedPath("web/help-%s.htt".format(currentLanguage)))
					.parseTemplate(
						(string name)
						{
							switch (name)
							{
								case "about" : return site.about;
								default: throw new Exception("Unknown variable in help template: " ~ name);
							}
						}
					));
				break;

			// dlang.org front page iframes
			case "frame-discussions":
				bodyClass = "frame";
				breadcrumbs ~= title = _!"Forum activity summary";
				discussionFrameDiscussions();
				break;
			case "frame-announcements":
				bodyClass = "frame";
				breadcrumbs ~= title = _!"Forum activity summary";
				discussionFrameAnnouncements();
				break;

			case "feed":
			{
				enforce(path.length > 1, _!"Feed type not specified");
				enforce(path[1]=="posts" || path[1]=="threads", _!"Unknown feed type");
				bool threadsOnly = path[1] == "threads";
				string groupUrlName;
				if (path.length > 2)
					groupUrlName = path[2];
				auto hours = to!int(parameters.get("hours", text(FEED_HOURS_DEFAULT)));
				enforce(hours <= FEED_HOURS_MAX, _!"hours parameter exceeds limit");
				auto groupInfo = getGroupInfoByUrl(groupUrlName);
				if (groupUrlName && !groupInfo)
					groupInfo = getGroupInfo(groupUrlName);
				if (groupUrlName && !groupInfo)
					throw new NotFoundException(_!"No such group");
				return getFeed(groupInfo, threadsOnly, hours).getResponse(request);
			}
			case "github-webhook":
				foreach (service; services!GitHub)
					service.handleWebHook(request);
				return response.serveText("DFeed OK\n");

			case "js":
			case "css":
			case "images":
			case "files":
			case "ircstats":
			case "favicon.ico":
			case ".well-known":
				return serveFile(response, pathStr[1..$]);

			case "robots.txt":
				return serveFile(response, config.indexable ? "robots_public.txt" : "robots_private.txt");

			case "static":
				enforce(path.length > 2);
				return serveFile(response, path[2..$].join("/"));
			case "static-bundle":
				enforce(path.length > 2);
				return makeBundle(path[1], path[2..$].join("/"));

			default:
				return response.writeError(HttpStatusCode.NotFound);
		}
	}
	catch (Redirect r)
	{
		cookies = user.save();
		return response.redirect(r.url);
	}
	catch (CaughtException e)
	{
		//return response.writeError(HttpStatusCode.InternalServerError, "Unprocessed exception: " ~ e.msg);
		if (cast(NotFoundException) e)
		{
			breadcrumbs ~= title = _!"Not Found";
			status = HttpStatusCode.NotFound;
		}
		else
		{
			breadcrumbs ~= title = _!"Error";
			status = HttpStatusCode.InternalServerError;
		}
		auto text = encodeHtmlEntities(e.msg).replace("\n", "<br>");
		debug text ~= `<pre>` ~ encodeHtmlEntities(e.toString()) ~ `</pre>`;
		html.clear();
		html.put(
			`<table class="forum-table forum-error">` ~
				`<tr><th>`, encodeHtmlEntities(title), `</th></tr>` ~
				`<tr><td class="forum-table-message">`, text, `</td></tr>` ~
			`</table>`);
	}

	assert(title, "No title");
	assert(html.length, "No HTML");
	if (breadcrumbs.length) breadcrumbs = [`<a href="/">` ~ _!`Index` ~ `</a>`] ~ breadcrumbs;

	if (user.isLoggedIn())
		tools ~= `<a href="/logout?url=__URL__">` ~ _!`Log out` ~ ` ` ~ encodeHtmlEntities(user.getName()) ~ `</a>`;
	else
		tools ~= `<a href="/loginform?url=__URL__">` ~ _!`Log in` ~ `</a>`;
	tools ~= `<a href="/settings">` ~ _!`Settings` ~ `</a>`;
	tools ~= `<a href="/help">` ~ _!`Help` ~ `</a>`;

	string toolStr = tools
		.map!(t => `<div class="tip">` ~ t ~ `</div>`)
		.join(" ");
	jsVars["toolsTemplate"] = toJson(toolStr);
	toolStr =
		toolStr.replace("__URL__",  encodeUrlParameter(returnPage));
	toolStr =
		`<div id="forum-tools-right">` ~ toolStr ~ `</div>` ~
		`<div id="forum-tools-left">` ~
		breadcrumbs.join(` &raquo; `) ~ `</div>`
	;
	string htmlStr = cast(string) html.get(); // html contents will be overwritten on next request

	auto pendingNotice = userSettings.pendingNotice;
	if (pendingNotice)
	{
		userSettings.pendingNotice = null;
		auto parts = pendingNotice.findSplit(":");
		auto kind = parts[0];
		switch (kind)
		{
			case "draft-deleted":
			{
				auto draftID = parts[2];
				htmlStr =
					`<div class="forum-notice">` ~ _!`Draft discarded.` ~ ` <a href="/posting/` ~ encodeHtmlEntities(draftID) ~ `">` ~ _!`Undo` ~ `</a></div>` ~ htmlStr;
				break;
			}
			case "settings-saved":
				htmlStr =
					`<div class="forum-notice">` ~ _!`Settings saved.` ~ `</div>` ~ htmlStr;
				break;
			default:
				throw new Exception("Unknown kind of pending notice: " ~ kind);
		}
	}

	jsVars["enableKeyNav"] = userSettings.enableKeyNav;
	jsVars["autoOpen"] = userSettings.autoOpen;
	jsVars["localization"] = getJsStrings();

	string[] extraJS;

	// Add jQuery fallback only if local copy exists
	import std.file : exists;
	static immutable jqueryPath = "/js/jquery-1.7.2.min.js";
	if (resolveStaticFileBase(jqueryPath))
		extraJS ~= `window.jQuery || document.write('\x3Cscript src="` ~ staticPath(jqueryPath) ~ `">\x3C/script>');`;

	if (jsVars.length)
		extraJS ~= "var %-(%s,%);".format(jsVars.byKeyValue.map!(pair => pair.key ~ "=" ~ pair.value));

	cookies = user.save();
	foreach (cookie; cookies)
		if (cookie.length > 4096 * 15/16)
		{
			htmlStr =
				`<div class="forum-notice">` ~ _!`Warning: cookie size approaching RFC 2109 limit.` ~
				_!`Please consider %screating an account%s to avoid losing your read post history.`.format(
					`<a href="/registerform">`,
					`</a>`
				) ~ `</div>` ~ htmlStr;
			break;
		}

	string searchOptionStr;
	{
		struct SearchOption { string name, value; }
		SearchOption[] searchOptions;

		searchOptions ~= SearchOption(_!"Forums", "forum");
		if (currentGroup)
			searchOptions ~= SearchOption(_!"%s group".format(currentGroup.publicName), "group:" ~ currentGroup.internalName.searchTerm);
		if (currentThread)
			searchOptions ~= SearchOption(_!"This thread", "threadmd5:" ~ currentThread.getDigestString!MD5().toLower());

		foreach (i, option; searchOptions)
			searchOptionStr ~=
				`<option value="` ~ encodeHtmlEntities(option.value) ~ `"` ~ (i==searchOptions.length-1 ? ` selected` : ``) ~ `>` ~
					encodeHtmlEntities(option.name) ~ `</option>`;
	}

	// Disable HTTP caching, as we're serving dynamic content
	response.disableCache();

	// Cache the template with resolved static resources and bundling
	static Cached!string pageTemplateCache;
	if (!pageTemplateCache.isValid)
	{
		Cached!string newCache;

		auto skelPath = optimizedPath("web/skel.htt");
		auto page = readText(skelPath);
		newCache.addFile(skelPath);

		// Render navigation (now cacheable since it doesn't depend on currentGroup)
		page = renderNav(page);

		// First pass: resolve only static: placeholders, tracking files
		page = parseTemplate(page, (string name) {
			if (name.startsWith("static:"))
			{
				auto resourcePath = name[7..$];
				auto resolvedBase = resolveStaticFileBase(resourcePath)
					.enforce("Static file not found: " ~ resourcePath);
				auto resolvedFile = resolvedBase ~ resourcePath;
				newCache.addFile(resolvedFile);
				return staticPath(resourcePath);
			}
			return null; // Don't touch other placeholders
		});

		debug {} else
		{
			// Bundle the resolved static resources
			page = createBundles(page, re!`<link rel="stylesheet" href="(/[^/][^"]*?)" ?/?>`);
			page = createBundles(page, re!`<script type="text/javascript" src="(/[^/][^"]*?\.js)"></script>`);
		}

		newCache.value = page;
		pageTemplateCache = newCache;
	}
	auto page = pageTemplateCache.value;

	// Substitute remaining template variables with page-specific content
	string getVar(string name)
	{
		switch (name)
		{
			case "title"          : return encodeHtmlEntities(title);
			case "content"        : return htmlStr;
			case "extraheaders"   : return extraHeaders.join();
			case "extrajs"        : return extraJS.join();
			case "bodyclass"      : return bodyClass;
			case "tools"          : return toolStr;
			case "search-options" : return searchOptionStr;
			case "metadescription": return encodeHtmlEntities(metaDescription);
			default:
				if (name.skipOver("active-group:"))
				{
					return (currentGroup && name == currentGroup.urlName)
						? ` class="active"`
						: ``;
				}
				if (name.skipOver("static:"))
					return staticPath(name);
				throw new Exception("Unknown variable in template: " ~ name);
		}
	}
	page = parseTemplate(page, name => getVar(name).nonNull);

	response.serveData(page);
	response.setStatus(status);
	return response;
}

// Generic file-based cache
import std.datetime.systime : SysTime;
alias CacheKey = SysTime[string]; // fileName -> modificationTime

struct Cached(T)
{
	CacheKey key;
	T value;

	bool isValid()
	{
		import std.file : FileException;
		import dfeed.web.web.statics : timeLastModified;
		if (this is typeof(this).init)
			return false;
		foreach (fileName, mtime; key)
			try
				if (timeLastModified(fileName) != mtime)
					return false;
			catch (FileException)
				return false; // File no longer exists
		return true;
	}

	void addFile(string fileName)
	{
		import dfeed.web.web.statics : timeLastModified;
		key[fileName] = timeLastModified(fileName);
	}
}

string renderNav(string html)
{
	auto nav = inferList(html, [["<?category1?>"], ["<?category2?>"]]);
	auto nav2 = inferList(nav.itemSuffix, [["<?class1?>", "<?url1?>", "<?title1?>"], ["<?class2?>", "<?url2?>", "<?title2?>"]]);
	nav.itemSuffix = null; nav.varPrefix ~= null;

	return nav.render(groupHierarchy.filter!(set => set.visible).map!(set =>
		[set.shortName, nav2.render(set.groups.map!(group => [
			`<?active-group:` ~ group.urlName ~ `?>`,
			"/group/" ~ group.urlName,
			 group.navName ? group.navName : group.publicName,
		]).array)]
	).array);
}

static string parseTemplate(string data, scope string delegate(string) dictionary)
{
	import ae.utils.textout;
	StringBuilder sb;
	sb.preallocate(data.length / 100 * 110);
	while (true)
	{
		auto startpos = data.indexOf("<?");
		if (startpos==-1)
			break;
		auto endpos = data.indexOf("?>");
		if (endpos<startpos+2)
			throw new Exception("Bad syntax in template");
		string token = data[startpos+2 .. endpos];
		auto value = dictionary(token);
		if (value is null)
		{
			// Don't substitute this placeholder, keep it as-is
			sb.put(data[0 .. endpos+2]);
		}
		else
		{
			sb.put(data[0 .. startpos], value);
		}
		data = data[endpos+2 .. $];
	}
	sb.put(data);
	return sb.get();
}
